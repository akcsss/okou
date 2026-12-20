//! Run-owned, outbound-only node. The CLI registers local services over a
//! Unix socket. The guest owns one iroh endpoint for the Run.
use super::{
    context::{NodeContext, NodeContextOptions, NodeKind},
    frame::{Control, OpenPayload, read_json, write_json},
    iroh::{
        endpoint::{
            IrohEndpointConfig, apply_relay_urls, build_endpoint, endpoint_direct_addrs,
            ordered_host_relay_urls, wait_relay_online,
        },
        identity::IrohIdentity,
        server::spawn_server_sandbox,
    },
    policy::SessionPolicy,
    ticket::{PublicKeySet, TicketKeys, now_unix, parse_key_set},
};
use crate::directories::DirectoryBrowser;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io,
    sync::{Arc, RwLock},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpStream, UnixListener, UnixStream},
    sync::OnceCell,
    task::JoinSet,
    time::timeout,
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Close the endpoint even when initialization or a dial is cancelled.
pub(super) struct GuestEndpoint(pub(super) iroh::Endpoint);

impl Drop for GuestEndpoint {
    fn drop(&mut self) {
        if !self.0.is_closed() {
            let endpoint = self.0.clone();
            tokio::spawn(async move { endpoint.close().await });
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Publication {
    subject: String,
    targets: Vec<String>,
    agent_port: Option<u16>,
    context: Option<String>,
    endpoint_id: Option<String>,
    transport_path: Option<String>,
}

async fn reject(
    stream: &mut (impl tokio::io::AsyncWrite + Unpin),
    code: &str,
    message: &str,
) -> io::Result<()> {
    let _ = write_json(
        stream,
        &Control::Error {
            code: code.into(),
            message: message.into(),
        },
    )
    .await;
    let _ = stream.shutdown().await;
    Ok(())
}

pub(super) fn published_port(target: &str) -> Option<u16> {
    let digits = target.strip_prefix("tcp://127.0.0.1:")?;
    let port = digits.parse::<u16>().ok()?;
    (port != 0 && port.to_string() == digits).then_some(port)
}

impl Publication {
    pub(crate) fn subject(&self) -> &str {
        &self.subject
    }

    pub(crate) fn allows_target(&self, target: &str) -> bool {
        self.targets.iter().any(|allowed| allowed == target)
    }

    pub(crate) fn endpoint_id(&self) -> Option<&str> {
        self.endpoint_id.as_deref()
    }

    pub(crate) fn transport_path(&self) -> Option<&str> {
        self.transport_path.as_deref()
    }

    pub(crate) fn with_iroh_binding(&self, endpoint_id: String, transport_path: String) -> Self {
        Self {
            endpoint_id: Some(endpoint_id),
            transport_path: Some(transport_path),
            ..self.clone()
        }
    }

    pub(super) async fn serve<S>(
        self: Arc<Self>,
        mut stream: S,
        policy: SessionPolicy,
        draining: bool,
        now: impl FnOnce() -> u64,
    ) -> io::Result<()>
    where
        S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        let open: OpenPayload = timeout(Duration::from_secs(10), read_json(&mut stream)).await??;
        if let Err(err) = policy.check_open(draining, now()) {
            return reject(&mut stream, err.code, &err.message).await;
        }
        if !policy.claims().allows(&open.target)
            || !self.allows_target(&open.target)
            || open.operation.is_some()
            || open.address.is_some()
            || open.pair_id.is_some()
            || open.authorization.is_some()
        {
            return reject(&mut stream, "policy_denied", "Target not authorized").await;
        }
        if open.target == "svc:agent"
            && let Some(path) = &self.context
        {
            let Ok(Ok(mut local)) =
                timeout(Duration::from_secs(10), UnixStream::connect(path)).await
            else {
                return reject(&mut stream, "refused", "Local service unavailable").await;
            };
            write_json(&mut stream, &Control::Opened).await?;
            tokio::io::copy_bidirectional(&mut stream, &mut local).await?;
            return Ok(());
        }
        let port = if open.target == "svc:agent" {
            self.agent_port
        } else {
            published_port(&open.target)
        };
        let Some(port) = port else {
            return reject(&mut stream, "refused", "Unknown target").await;
        };
        let Ok(Ok(mut local)) = timeout(
            Duration::from_secs(10),
            TcpStream::connect(("127.0.0.1", port)),
        )
        .await
        else {
            return reject(&mut stream, "refused", "Local service unavailable").await;
        };
        write_json(&mut stream, &Control::Opened).await?;
        tokio::io::copy_bidirectional(&mut stream, &mut local).await?;
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Registration {
    ports: Vec<u16>,
    agent_port: Option<u16>,
    context: bool,
}

fn registration_targets(registration: &Registration) -> Result<Vec<String>, &'static str> {
    if registration.ports.contains(&0) || registration.agent_port == Some(0) {
        return Err("Port must be non-zero");
    }
    let mut targets: Vec<_> = registration
        .ports
        .iter()
        .map(|p| format!("tcp://127.0.0.1:{p}"))
        .collect();
    if registration.agent_port.is_some() {
        targets.push("svc:agent".into());
    }
    if registration.context {
        if !targets.is_empty() {
            return Err("Context must be isolated");
        }
        targets.push("svc:agent:context".into());
    }
    if targets.is_empty()
        || targets.len() > 32
        || targets
            .iter()
            .collect::<std::collections::HashSet<_>>()
            .len()
            != targets.len()
    {
        return Err("Expected 1 to 32 distinct targets");
    }
    Ok(targets)
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Offer {
    run_id: Uuid,
    node_id: Uuid,
    subject: String,
    #[serde(flatten)]
    keys: PublicKeySet,
    iroh_relays: Vec<String>,
    iroh_relay_token: String,
}
#[derive(Deserialize)]
#[serde(untagged)]
enum Request {
    #[serde(rename_all = "camelCase")]
    DialV3 {
        endpoint_id: String,
        #[serde(default)]
        relay_urls: Vec<String>,
        #[serde(default)]
        relay_token: Option<String>,
        #[serde(default)]
        direct_addrs: Vec<String>,
    },
    Publish(Registration),
}
// A publisher owns its sessions independently of the shared QUIC endpoint.
#[derive(Clone)]
pub(crate) struct Published {
    pub ctx: Arc<NodeContext>,
    pub service: Arc<Publication>,
}

#[derive(Default)]
pub(crate) struct Publications(RwLock<HashMap<String, Published>>);

impl Publications {
    pub fn lookup(&self, audience: &str) -> Option<Published> {
        self.0.read().ok()?.get(audience).cloned()
    }

    fn remove(&self, audience: &str) {
        if let Some(entry) = self
            .0
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(audience)
        {
            entry.ctx.shutdown();
        }
    }
}

struct RunEndpoint {
    identity: IrohIdentity,
    endpoint: GuestEndpoint,
    relay_urls: OnceCell<Vec<String>>,
    services: Arc<Publications>,
}

impl RunEndpoint {
    async fn start(shutdown: CancellationToken) -> Result<Self, String> {
        let identity = IrohIdentity::ephemeral();
        let endpoint = GuestEndpoint(
            build_endpoint(
                &identity,
                &IrohEndpointConfig {
                    accept_inbound: true,
                    ..Default::default()
                },
            )
            .await?,
        );
        let services = Arc::new(Publications::default());
        spawn_server_sandbox(endpoint.0.clone(), services.clone(), shutdown);
        Ok(Self {
            identity,
            endpoint,
            relay_urls: OnceCell::new(),
            services,
        })
    }
}

struct Node {
    shutdown: CancellationToken,
    client: reqwest::Client,
    base: String,
    token: String,
    run_id: Uuid,
    incoming: OnceCell<RunEndpoint>,
}
impl Node {
    fn post(&self, endpoint: &str, body: &Value) -> reqwest::RequestBuilder {
        self.client
            .post(format!("{}/api/node-tunnel/sandbox/{endpoint}", self.base))
            .bearer_auth(&self.token)
            .json(body)
    }
    async fn handle(
        &self,
        mut control: UnixStream,
        publisher: Arc<tokio::sync::Semaphore>,
    ) -> Result<(), String> {
        let request: Request = timeout(Duration::from_secs(5), read_json(&mut control))
            .await
            .map_err(|_| "Registration timed out")?
            .map_err(|_| "Invalid registration")?;
        let registration = match request {
            Request::DialV3 {
                endpoint_id,
                relay_urls,
                relay_token,
                direct_addrs,
            } => {
                return tokio::select! {
                    _ = self.shutdown.cancelled() => Ok(()),
                    result = super::sandbox_client::dial_v3(
                        control,
                        super::sandbox_client::DialV3Target {
                            endpoint_id,
                            relay_urls,
                            relay_token,
                            direct_addrs,
                        },
                    ) => result,
                };
            }
            Request::Publish(value) => value,
        };
        let targets = registration_targets(&registration)?;
        let _permit = publisher
            .try_acquire_many(targets.len() as u32)
            .map_err(|_| "Too many published targets")?;
        let server = self
            .incoming
            .get_or_try_init(|| RunEndpoint::start(self.shutdown.clone()))
            .await?;
        let node_id = Uuid::new_v4();
        let kind = if registration.context {
            "context"
        } else {
            "sandbox"
        };
        let audience = format!("{kind}:{}:{node_id}", self.run_id);
        // Finish outstanding writes before releasing, including a partial multi-port registration.
        let result = async {
            self.publish(server, node_id, &audience, &registration, &targets)
                .await?;
            write_json(
                &mut control,
                &json!({"runId":self.run_id,"targets":targets}),
            )
            .await
            .map_err(|_| "Publisher closed".to_string())?;
            tokio::select! {
                _ = self.shutdown.cancelled() => {},
                _ = control.read_u8() => {},
            }
            Ok(())
        }
        .await;
        server.services.remove(&audience);
        if self
            .post("release", &json!({"nodeId":node_id}))
            .send()
            .await
            .and_then(reqwest::Response::error_for_status)
            .is_err()
        {
            tracing::warn!("Sandbox registration could not be released before Run cleanup");
        }
        result
    }

    async fn publish(
        &self,
        server: &RunEndpoint,
        node_id: Uuid,
        audience: &str,
        registration: &Registration,
        targets: &[String],
    ) -> Result<(), String> {
        let endpoint = &server.endpoint.0;
        let identity = &server.identity;
        let binding = format!("sandbox:{}:{node_id}", self.run_id);
        let mut first = None;
        for target in targets {
            let proof_ts = now_unix();
            let body = json!({
                "registration": "run",
                "nodeId": node_id,
                "targets": [target],
                "irohTransport": {
                    "endpointId": identity.endpoint_id_hex(),
                    "endpointProof": identity.sign_endpoint_proof(&binding, proof_ts),
                    "proofTimestamp": proof_ts,
                    "relayUrls": ordered_host_relay_urls(endpoint, server.relay_urls.get().map_or(&[], Vec::as_slice)),
                    "directAddrs": endpoint_direct_addrs(endpoint),
                },
            });
            let offer = self
                .post("offer", &body)
                .send()
                .await
                .and_then(reqwest::Response::error_for_status)
                .map_err(|_| "Sandbox registration refused")?
                .json::<Offer>()
                .await
                .map_err(|_| "Invalid Sandbox registration")?;
            if offer.run_id != self.run_id || offer.node_id != node_id {
                return Err("Wrong Sandbox assignment".into());
            }
            if offer.iroh_relays.is_empty() || offer.iroh_relay_token.is_empty() {
                return Err("Missing Sandbox iroh credentials".into());
            }
            first.get_or_insert(offer);
        }
        let offer = first.ok_or("Missing Sandbox service")?;
        let ctx = NodeContext::new(NodeContextOptions {
            kind: NodeKind::Sandbox,
            desktop_version: None,
            keys: TicketKeys::from_keys_url(
                format!("{}/api/node-tunnel/keys", self.base),
                parse_key_set(&offer.keys),
            ),
            directories: Arc::new(DirectoryBrowser::new("/".into())),
            node_id: Some(audience.to_owned()),
        });
        ctx.update_state(|s| s.endpoint_id = Some(identity.endpoint_id_hex()));
        let service = Arc::new(Publication {
            subject: offer.subject,
            targets: if registration.context {
                vec!["svc:agent".into()]
            } else {
                targets.to_vec()
            },
            context: registration
                .context
                .then(|| format!("/tmp/okou-context-{}.sock", self.run_id)),
            agent_port: registration.agent_port,
            endpoint_id: None,
            transport_path: None,
        });
        server
            .services
            .0
            .write()
            .map_err(|_| "Service registry unavailable")?
            .insert(audience.to_owned(), Published { ctx, service });
        server
            .relay_urls
            .get_or_try_init(|| async {
                let urls =
                    apply_relay_urls(endpoint, &offer.iroh_relays, Some(&offer.iroh_relay_token))
                        .await?;
                let _ = wait_relay_online(endpoint, Duration::from_secs(2)).await;
                Ok::<_, String>(urls)
            })
            .await?;
        Ok(())
    }
}

pub async fn run(run_id: Uuid) -> Result<(), String> {
    let token = std::env::var("OKOU_TOKEN").map_err(|_| "Missing Run credential")?;
    let base =
        std::env::var("OKOU_API_BACKEND_URL").unwrap_or_else(|_| "https://api.okou.ai".into());
    let base = base.trim_end_matches('/');
    let base = if base.starts_with("http") {
        base.to_owned()
    } else {
        format!("https://{base}")
    };
    let client = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .map_err(|_| "HTTP client unavailable")?;
    let node = Node {
        shutdown: CancellationToken::new(),
        client,
        base,
        token,
        run_id,
        incoming: OnceCell::new(),
    };
    let path = format!("/tmp/okou-node-{run_id}.sock");
    let listener = UnixListener::bind(&path).map_err(|_| "Cannot bind Run socket")?;
    let mut stdout = tokio::io::stdout();
    stdout.write_u8(1).await.map_err(|_| "Guest closed")?;
    stdout.flush().await.map_err(|_| "Guest closed")?;
    let mut stdin = tokio::io::stdin();
    let node = Arc::new(node);
    let mut clients = JoinSet::new();
    let publisher = Arc::new(tokio::sync::Semaphore::new(32));
    loop {
        tokio::select! {
            _=stdin.read_u8()=>break,
            Some(_)=clients.join_next()=>{},
            result=listener.accept(),if clients.len()<64=>{
                let Ok((control,_))=result else {break;};
                let node=node.clone();
                let publisher=publisher.clone();
                clients.spawn(async move {
                    if let Err(message)=node.handle(control,publisher).await {tracing::warn!(%message,"Sandbox connection stopped");}
                });
            }
        }
    }
    node.shutdown.cancel();
    // The Guest waits two seconds. A Run deletion also cascades registrations.
    let _ = timeout(Duration::from_secs(1), async {
        while clients.join_next().await.is_some() {}
    })
    .await;
    clients.shutdown().await;
    // A spawned Drop task cannot finish once the Run's Tokio runtime exits.
    if let Some(server) = node.incoming.get() {
        let _ = timeout(Duration::from_secs(1), server.endpoint.0.close()).await;
    }
    let _ = tokio::fs::remove_file(&path).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::node::frame::ClientInfo;
    use crate::node::ticket::TicketClaims;
    use crate::node::{iroh::CONTROL_VERSION, session::LinkKind};

    async fn run_open(
        publication: Arc<Publication>,
        claims: TicketClaims,
        draining: bool,
        target: &str,
    ) -> Control {
        let policy = SessionPolicy::admit(
            LinkKind::Sandbox(publication.clone()),
            [CONTROL_VERSION; 2],
            claims,
            ClientInfo {
                kind: "web".into(),
                version: "test".into(),
            },
        )
        .unwrap();
        let (mut stream, server_io) = tokio::io::duplex(64 * 1024);
        let server_task = tokio::spawn(async move {
            publication
                .serve(server_io, policy, draining, now_unix)
                .await
        });
        let target = target.to_string();
        write_json(
            &mut stream,
            &OpenPayload {
                pair_id: None,
                authorization: None,
                operation: None,
                address: None,
                target,
                reason: None,
                thread_id: None,
                thread_title: None,
            },
        )
        .await
        .unwrap();
        let reply = read_json::<Control>(&mut stream).await.unwrap();
        drop(stream);
        server_task.await.unwrap().unwrap();
        reply
    }

    fn test_claims(scope: &str, exp: u64) -> TicketClaims {
        TicketClaims {
            service: None,
            owner: false,
            sub: "org_1:user_1".into(),
            scope: vec![scope.into()],
            exp,
            access_version: None,
            access_exp: None,
            bridge: None,
            endpoint_id: Some("host".into()),
        }
    }

    #[tokio::test]
    async fn serve_reports_distinct_errors_for_draining_expired_and_refused_targets() {
        let missing_sock = format!("/tmp/okou-missing-{}.sock", Uuid::new_v4());
        let pub_ctx = Arc::new(Publication {
            subject: "org_1:user_1".into(),
            targets: vec!["svc:agent".into()],
            agent_port: None,
            context: Some(missing_sock),
            endpoint_id: Some("host".into()),
            transport_path: None,
        });

        let reply = run_open(
            pub_ctx.clone(),
            test_claims("svc:agent", now_unix() + 60),
            true,
            "svc:agent",
        )
        .await;
        assert!(
            matches!(&reply, Control::Error { code, .. } if code == "going_away"),
            "{reply:?}"
        );

        let reply = run_open(
            pub_ctx.clone(),
            test_claims("svc:agent", now_unix().saturating_sub(1)),
            false,
            "svc:agent",
        )
        .await;
        assert!(
            matches!(&reply, Control::Error { code, .. } if code == "unauthorized"),
            "{reply:?}"
        );

        let reply = run_open(
            pub_ctx.clone(),
            test_claims("svc:agent", now_unix() + 60),
            false,
            "tcp://127.0.0.1:8080",
        )
        .await;
        assert!(
            matches!(&reply, Control::Error { code, .. } if code == "policy_denied"),
            "{reply:?}"
        );

        let reply = run_open(
            pub_ctx,
            test_claims("svc:agent", now_unix() + 60),
            false,
            "svc:agent",
        )
        .await;
        assert!(
            matches!(&reply, Control::Error { code, .. } if code == "refused"),
            "{reply:?}"
        );

        let pub_no_port = Arc::new(Publication {
            subject: "org_1:user_1".into(),
            targets: vec!["svc:agent".into()],
            agent_port: None,
            context: None,
            endpoint_id: Some("host".into()),
            transport_path: None,
        });
        let reply = run_open(
            pub_no_port,
            test_claims("svc:agent", now_unix() + 60),
            false,
            "svc:agent",
        )
        .await;
        assert!(
            matches!(&reply, Control::Error { code, .. } if code == "refused"),
            "{reply:?}"
        );
    }

    #[test]
    fn registration_targets_rejects_zero_ports_and_mixed_context() {
        assert_eq!(
            registration_targets(&Registration {
                ports: vec![0],
                agent_port: None,
                context: false,
            }),
            Err("Port must be non-zero")
        );
        assert_eq!(
            registration_targets(&Registration {
                ports: vec![8080],
                agent_port: Some(0),
                context: false,
            }),
            Err("Port must be non-zero")
        );
        assert_eq!(
            registration_targets(&Registration {
                ports: vec![8080],
                agent_port: None,
                context: true,
            }),
            Err("Context must be isolated")
        );
        assert_eq!(
            registration_targets(&Registration {
                ports: vec![8080],
                agent_port: Some(9090),
                context: false,
            }),
            Ok(vec!["tcp://127.0.0.1:8080".into(), "svc:agent".into()])
        );
        assert_eq!(
            registration_targets(&Registration {
                ports: vec![],
                agent_port: None,
                context: true,
            }),
            Ok(vec!["svc:agent:context".into()])
        );
    }
}

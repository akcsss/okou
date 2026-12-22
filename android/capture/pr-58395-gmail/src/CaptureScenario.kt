package ai.okou.android.capture

import ai.okou.android.CHAT_PERSONAL
import ai.okou.android.CaptureNavigation
import ai.okou.android.ComposerApiFixture
import ai.okou.android.HISTORY_LAST_EVENT
import ai.okou.android.ScreenCapture
import ai.okou.android.historyEventWire
import ai.okou.android.jsonResponse
import ai.okou.android.pkgSelector
import ai.okou.android.pkgText
import ai.okou.android.runNativeCase
import ai.okou.android.testAuthenticationState
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.uiautomator.waitForStableInActiveWindow
import kotlinx.serialization.json.JsonPrimitive
import okio.ByteString.Companion.encodeUtf8
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class CaptureScenario {
    @Test
    fun gmailApproval() =
        runNativeCase("gmail-failure", "gmail-hierarchy") {
            preserveAppState()
            val auth = preserveAuth()
            val chats = app.chatService
            val composer = app.composerService
            val fixture = ComposerApiFixture(simulateHistory = false)
            onCleanup {
                app.chatService = chats
                app.composerService = composer
                fixture.close()
            }
            val request = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
            val encoded =
                """{"v":1,"confirmation":"member"}""".encodeUtf8().base64Url().trimEnd('=')
            val url = "/elicitation/$request?payload=$encoded&threadId=$CHAT_PERSONAL"
            val reply = "读取邮件前，请先确认以下请求。\n\n[Review request]($url)"
            fixture.chats.setHistoryEvents(
                CHAT_PERSONAL,
                listOf(
                    historyEventWire(
                        "51385000-0000-4000-8000-000000000011",
                        1,
                        type = "input.prompt",
                        payload =
                            """{"userMessage":{"version":1,"parts":[{"type":"text","text":"读一下这个邮件"}]}}""",
                    ),
                    historyEventWire(
                        "51385000-0000-4000-8000-000000000012",
                        2,
                        payload = """{"content":${JsonPrimitive(reply)}}""",
                    ),
                    historyEventWire(
                        HISTORY_LAST_EVENT,
                        3,
                        type = "run.completed",
                        payload = "null",
                    ),
                ),
            )
            fixture.chats.interceptCommandPath("/api/mcp-connectors/tools/form", "GET") {
                jsonResponse(
                    """
                    {
                      "payload": {
                        "v":1,"source":"google-gmail-mcp",
                        "message":"This agent needs your permission to read content from outside its approved list based on your organization's policy. Do you want to allow this?",
                        "toolContext":"google-gmail-mcp · get_thread · primary · test@example.org",
                        "requestedSchema": {
                           "type":"object",
                           "properties":{"approval_choice":{"type":"string","enum":["ALLOW_ONCE","DENY_ONCE","ALLOW_TOOL_ALWAYS"],"enumNames":["Allow once","Don't allow","Always allow this tool"]}},
                           "required":["approval_choice"]
                        }
                      },
                      "source":"provider",
                      "token":"11111111-2222-4333-8444-555555555555"
                    }
                    """
                        .trimIndent(),
                )
            }
            app.chatService = fixture.service
            app.composerService = fixture.service
            auth.state.value = testAuthenticationState()
            launchMainAndTrackReadyJobs()
            val nav = CaptureNavigation(instrumentation)
            nav.reveal(app.pkgSelector().scrollable(true), app.pkgText("Personal chat")).click()
            nav.await(app.pkgText("Read email conversations"))
            val option = app.pkgText("Always allow")
            nav.await(option)
            device.waitForStableInActiveWindow(stableTimeoutMs = 3000L).screenshot?.recycle()
            nav.await(option)
            ScreenCapture.takeScreenshot("gmail.png")
        }
}

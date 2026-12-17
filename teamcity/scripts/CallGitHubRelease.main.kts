@file:DependsOn("org.json:json:20231013")

import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.util.concurrent.TimeUnit

// Verify an existing release before dispatch and check registration after success.
// Arguments are unchanged for older TeamCity configurations.
if (args.size != 6) {
    System.err.println("Arguments: octopusModule githubToken currentCommit versionToRelease timeoutInMinutes eventType")
    System.exit(-1)
}

val octopusModule = args[0]
val githubToken = args[1]
val currentCommit = args[2]
val versionToRelease = args[3]
val timeoutMinutes = args[4].toIntOrNull() ?: -1
if (timeoutMinutes < 0) {
    System.err.println("timeoutInMinutes must be a non-negative integer, got: ${args[4]}")
    System.exit(-1)
}
val eventType = args[5]

// Both values are interpolated into request URLs. Rejecting anything that would
// need escaping here means URI building cannot fail later, so the request path has
// to handle transport errors only.
for ((name, value) in listOf("octopusModule" to octopusModule, "versionToRelease" to versionToRelease)) {
    if (!Regex("^[A-Za-z0-9][A-Za-z0-9._+-]*$").matches(value)) {
        System.err.println("$name contains characters that cannot appear in a request URL: '$value'")
        System.exit(-1)
    }
}

val repo = "octopusden/$octopusModule"
val apiRoot = "https://api.github.com"
val api = "$apiRoot/repos/$repo"

class Response(val statusCode: Int, val text: String) {
    // Null when the body is empty or not JSON: a 2xx is no guarantee of JSON (a proxy
    // or WAF interstitial can answer 200 with HTML), and an uncaught JSONException
    // would replace the actionable build problem with a stack trace. Callers treat
    // null as a failed read and retry.
    fun json(): JSONObject? = try {
        if (text.isBlank()) null else JSONObject(text)
    } catch (e: Exception) {
        null
    }
}

// Minimal GitHub client on java.net.HttpURLConnection, which every JDK supports.
// A transport failure is reported as status 0 so callers retry through their normal
// non-2xx path instead of the script dying with a stack trace. Only IOException is
// caught: anything else is a defect in this script and should surface as one.
fun request(method: String, url: String, body: String? = null): Response {
    var connection: HttpURLConnection? = null
    return try {
        // URI().toURL() rather than URL(String): the latter is deprecated on JDK 20+
        // and would print a warning on every release build.
        val opened = URI(url).toURL().openConnection() as HttpURLConnection
        connection = opened
        opened.instanceFollowRedirects = false
        opened.requestMethod = method
        opened.connectTimeout = 15000
        opened.readTimeout = 30000
        opened.setRequestProperty("Authorization", "Bearer $githubToken")
        opened.setRequestProperty("Accept", "application/vnd.github+json")
        opened.setRequestProperty("X-GitHub-Api-Version", "2022-11-28")
        opened.setRequestProperty("User-Agent", "octopus-teamcity-release-poller")
        if (body != null) {
            opened.setRequestProperty("Content-Type", "application/json")
            opened.doOutput = true
            opened.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
        }
        val code = opened.responseCode
        val stream = if (code >= 400) opened.errorStream else opened.inputStream
        val text = stream?.use { BufferedReader(InputStreamReader(it, Charsets.UTF_8)).readText() } ?: ""
        Response(code, text)
    } catch (e: IOException) {
        Response(0, "transport error: ${e.javaClass.simpleName}: ${e.message}")
    } finally {
        connection?.disconnect()
    }
}

fun get(url: String): Response = request("GET", url)

fun post(url: String, body: String): Response = request("POST", url, body)

// Status 0 means the request never got an HTTP answer, so the status alone says
// nothing. Without this an agent with broken DNS or a blocked proxy would print
// "HTTP 0" once a minute for the whole timeout with no hint of the cause.
fun Response.why(): String = if (statusCode == 0) " — $text" else ""

// Emit a TeamCity build problem (escaped per TeamCity service-message rules).
fun buildProblem(description: String) {
    val escaped = description
        .replace("|", "||").replace("'", "|'")
        .replace("\n", "|n").replace("\r", "|r")
        .replace("[", "|[").replace("]", "|]")
    println("##teamcity[buildProblem description='$escaped' identity='github-release-$octopusModule']")
}

fun fail(description: String): Nothing {
    buildProblem(description)
    System.err.println(description)
    System.exit(3)
    throw IllegalStateException() // unreachable; satisfies Nothing
}

val tagName = "v$versionToRelease"
val web = "https://github.com/$repo"
val releaseUrl = "$web/releases/tag/$tagName"
val logRuns = "https://github.com/octopusden/octopus-release-log/actions/workflows/register-release.yml"
val logApi = "$apiRoot/repos/octopusden/octopus-release-log/contents/$octopusModule.txt"

// target_commitish can be "main" even for a release of an older commit.
fun checkTag() {
    var obj = get("$api/git/ref/tags/$tagName").successJson()?.optJSONObject("object")
    for (depth in 0..5) {
        val sha = obj?.optString("sha") ?: break
        if (!Regex("[0-9a-fA-F]{40}").matches(sha)) break
        when (obj?.optString("type")) {
            "commit" -> {
                if (!sha.equals(currentCommit, true))
                    fail("$releaseUrl points to $sha, but this build requested $currentCommit. Check the version and commit.")
                return
            }
            "tag" -> obj = get("$api/git/tags/$sha").successJson()?.optJSONObject("object")
            else -> fail("Cannot resolve $tagName to a commit. Inspect $releaseUrl.")
        }
    }
    fail("Cannot verify the commit of $tagName. Inspect $releaseUrl before retrying.")
}

fun Response.successJson(): JSONObject? = if (statusCode == 200) json() else null

fun registered(): Boolean? {
    val file = get(logApi).successJson() ?: return null
    if (file.optString("encoding") != "base64") return null
    val content = file.optString("content").replace("\n", "").replace("\r", "")
    if (content.isBlank()) return null
    val text = try {
        String(java.util.Base64.getDecoder().decode(content), Charsets.UTF_8)
    } catch (e: IllegalArgumentException) { return null }
    return text.lineSequence().any { it.trim() == versionToRelease }
}

fun confirmRegistration(waitMinutes: Int, actions: String) {
    var result = registered()
    for (minute in 1..waitMinutes) {
        if (result == true) break
        TimeUnit.MINUTES.sleep(1L)
        result = registered()
    }
    val help = "Check Register release in $actions and $logRuns. Re-run only the failed registration job. " +
        "Legacy check-and-register.yml can take up to 90 minutes."
    when (result) {
        true -> println("$releaseUrl is registered for $currentCommit.")
        false -> fail("$releaseUrl released but not registered. $help")
        null -> fail("$releaseUrl released, registration unknown. Verify access to $logApi. $help")
    }
}

// A truncated response cannot prove that a publication step did not run.
fun jobs(id: Long): List<JSONObject>? {
    val data = get("$api/actions/runs/$id/jobs?per_page=100").successJson() ?: return null
    val items = data.optJSONArray("jobs") ?: return null
    if (items.length() == 0 || data.optInt("total_count", -1) != items.length()) return null
    return (0 until items.length()).map { items.optJSONObject(it) ?: return null }
}

fun beforeUpload(list: List<JSONObject>?): Boolean {
    if (list == null) return false
    var failedBeforeUpload = false
    for (job in list) {
        val steps = job.optJSONArray("steps") ?: return false
        var failed = false
        for (i in 0 until steps.length()) {
            val step = steps.optJSONObject(i) ?: return false
            val name = step.optString("name")
            if (name == "Publish to Sonatype Nexus" && failed) failedBeforeUpload = true
            if (step.optString("conclusion") == "failure") {
                // A failed Central preflight can mean an earlier run published this version.
                if (name == "Preflight — is this version already on Maven Central?") return false
                failed = true
            }
            if (name.startsWith("Publish ") || name == "Push to docker registry" ||
                name == "Create release" || name.contains("before finishing")) {
                if (step.optString("conclusion") != "skipped" || step.optString("status") != "completed") return false
            }
        }
    }
    return failedBeforeUpload
}

// Recognise only the workflow_run convention used by the legacy callers.
// Unknown layouts require a confirmed log entry.
fun deferredRegistration(name: String): Boolean {
    if (name.isBlank()) return false
    val active = get("$api/actions/workflows/check-and-register.yml").successJson()
    if (active?.optString("state") != "active") return false
    val file = get("$api/contents/.github/workflows/check-and-register.yml").successJson() ?: return false
    val yaml = try {
        String(java.util.Base64.getMimeDecoder().decode(file.optString("content")), Charsets.UTF_8)
    } catch (e: IllegalArgumentException) { return false }
    val trigger = yaml.substringAfter("  workflow_run:\n", "").substringBefore("\n\n")
    val names = trigger.substringAfter("workflows: [", "").substringBefore("]").split(",")
    return names.any { it.trim().trim('"', '\'') == name } &&
        trigger.contains("completed") && !trigger.contains("branches") &&
        yaml.contains("octopusden/octopus-base/.github/workflows/common-check-and-register-release.yml@")
}

fun finishSuccessfulRun(id: Long, url: String, name: String) {
    checkTag()
    val list = jobs(id) ?: fail("Cannot verify registration jobs in $url. Check $logRuns.")
    val registration = list.filter { "Register release" in it.optString("name").split(" / ") }
    if (registration.any { it.optString("conclusion") == "success" }) {
        confirmRegistration(10, url)
    } else if (registration.all { it.optString("conclusion") == "skipped" } &&
        deferredRegistration(name)) {
        println("$releaseUrl exists. Registration through check-and-register.yml is still to come.")
    } else {
        confirmRegistration(0, url)
    }
}

val existing = get("$api/releases/tags/$tagName")
if (existing.statusCode == 200) {
    val release = existing.json()
    if (release?.optString("tag_name") != tagName || release.optBoolean("draft", true))
        fail("Cannot confirm a published release at $releaseUrl. Check the GitHub release.")
    checkTag()
    val marker = Regex("<!-- octopus-release-run: ([0-9]+)/[0-9]+ -->").find(release.optString("body"))
    val origin = marker?.groupValues?.get(1)?.let { "$web/actions/runs/$it" } ?: "$web/actions"
    confirmRegistration(0, origin)
    println("Release already complete. No dispatch sent.")
    System.exit(0)
}
if (existing.statusCode != 404)
    println("Release lookup returned HTTP ${existing.statusCode}. Continuing with the workflow snapshot.")

// List current repository_dispatch run IDs. Returns (ok, ids, reason): ok=false
// means the listing call itself failed (so the snapshot is unreliable), and reason
// carries what went wrong for the log.
fun listDispatchRunIds(): Triple<Boolean, Set<Long>, String> {
    val resp = get("$api/actions/runs?event=repository_dispatch&per_page=50")
    if (resp.statusCode / 100 != 2) return Triple(false, emptySet(), "HTTP ${resp.statusCode}${resp.why()}")
    val body = resp.json()
        ?: return Triple(false, emptySet(), "HTTP ${resp.statusCode} with an empty or non-JSON body")
    // An empty workflow_runs array is legitimate (no dispatch has ever run here); a
    // missing one is not, and treating it as "no previous runs" is exactly what lets
    // a historical run later be mistaken for the one this script triggered.
    val arr = body.optJSONArray("workflow_runs")
        ?: return Triple(false, emptySet(), "HTTP ${resp.statusCode} with no workflow_runs array")
    val ids = HashSet<Long>()
    for (i in 0 until arr.length()) ids.add(arr.getJSONObject(i).getLong("id"))
    return Triple(true, ids, "")
}

// Snapshot existing runs BEFORE dispatching so we only ever lock onto a NEW run
// afterwards — never a prior release's (possibly failed) run. A reliable baseline is
// mandatory: retry, and ABORT BEFORE dispatch if it can't be obtained (dispatching
// blind could make us mistake a historical run for this release).
var preExistingTmp: Set<Long>? = null
for (i in 1..3) {
    val (ok, ids, reason) = listDispatchRunIds()
    if (ok) { preExistingTmp = ids; break }
    println("Could not snapshot existing runs (attempt $i/3): $reason; retrying...")
    TimeUnit.SECONDS.sleep(5L)
}
val preExisting: Set<Long> = preExistingTmp
    ?: fail("Could not snapshot existing workflow runs before dispatching (GitHub API unavailable). Aborting before dispatch to avoid mis-tracking a prior run; please retry the release.")

// 1) Trigger the release. Build the body with org.json so special characters in
//    the arguments can't break the JSON.
val dispatchBody = JSONObject()
    .put("event_type", eventType)
    .put("client_payload", JSONObject().put("commit", currentCommit).put("project_version", versionToRelease))
    .toString()
val respCreate = post("$api/dispatches", dispatchBody)
if (respCreate.statusCode / 100 != 2) {
    fail("Failed to trigger release dispatch for $repo (HTTP ${respCreate.statusCode}): ${respCreate.text}")
}
println("Release dispatched for $repo version $versionToRelease. Watching for the new workflow run...")

// 2) Watch the run triggered by THIS dispatch: pick the newest repository_dispatch
//    run whose id was not present before the dispatch, then poll its conclusion and
//    fail fast on failure. (repository_dispatch client_payload is not exposed in the
//    runs API, so a "new id not seen before" match is used; concurrent dispatches of
//    the same repo are not disambiguated — releases are expected to be serial.)
var runId: Long? = null
var runUrl: String? = null
var attempt = 0
while (true) {
    attempt++
    if (attempt > timeoutMinutes) {
        val seen = runUrl?.let { " Last observed run: $it" } ?: " No new workflow run appeared."
        fail("Release for $repo $versionToRelease did not complete within $timeoutMinutes minute(s).$seen")
    }
    TimeUnit.MINUTES.sleep(1L)

    if (runId == null) {
        val runs = get("$api/actions/runs?event=repository_dispatch&per_page=50")
        if (runs.statusCode / 100 != 2) {
            println("Attempt $attempt: could not list runs (HTTP ${runs.statusCode}${runs.why()}); retrying...")
            continue
        }
        val runsBody = runs.json()
        if (runsBody == null) {
            println("Attempt $attempt: run listing returned an empty or non-JSON body; retrying...")
            continue
        }
        val arr = runsBody.optJSONArray("workflow_runs")
        var chosen: JSONObject? = null
        if (arr != null) {
            for (i in 0 until arr.length()) { // newest first
                val r = arr.getJSONObject(i)
                if (!preExisting.contains(r.getLong("id"))) { chosen = r; break }
            }
        }
        if (chosen == null) {
            println("Attempt $attempt: new release run not visible yet...")
            continue
        }
        // !! is safe: the null-check above `continue`s when chosen is null. A plain
        // smart-cast doesn't compile here — in a .main.kts the script body is a
        // closure, so the captured `var chosen` cannot be smart-cast.
        runId = chosen!!.getLong("id")
        runUrl = chosen!!.optString("html_url")
        println("Watching new run: $runUrl")
        continue
    }

    val runResp = get("$api/actions/runs/$runId")
    if (runResp.statusCode / 100 != 2) {
        println("Attempt $attempt: could not read run $runId (HTTP ${runResp.statusCode}${runResp.why()}); retrying...")
        continue
    }
    val run = runResp.json()
    if (run == null) {
        println("Attempt $attempt: run $runId returned an empty or non-JSON body; retrying...")
        continue
    }
    val status = run.optString("status")
    val conclusion = run.optString("conclusion")
    println("Attempt $attempt: run status=$status conclusion=$conclusion")
    if (status == "completed") {
        if (conclusion == "success") {
            println("Release run succeeded: $runUrl")
            // Belt-and-braces: confirm the release tag exists, retrying within the
            // remaining time budget so one transient tag GET (404 propagation delay /
            // 5xx) doesn't turn a real success into a false failure.
            while (true) {
                val tag = get("$api/releases/tags/v$versionToRelease")
                if (tag.successJson()?.optString("tag_name") == tagName && tag.json()?.optBoolean("draft", true) == false) {
                    finishSuccessfulRun(runId!!, runUrl ?: "$web/actions/runs/$runId", run.optString("name"))
                    println("Release tag v$versionToRelease is present.")
                    System.exit(0)
                }
                attempt++
                if (attempt > timeoutMinutes) {
                    fail("Release run for $repo succeeded but release tag v$versionToRelease was not confirmed within the timeout (last HTTP ${tag.statusCode}). See $runUrl")
                }
                println("Tag v$versionToRelease not confirmed yet (HTTP ${tag.statusCode}${tag.why()}); retrying...")
                TimeUnit.MINUTES.sleep(1L)
            }
        } else {
            val advice = if (run.optInt("run_attempt", 0) == 1 && beforeUpload(jobs(runId!!))) {
                "If this was temporary, re-run the failed jobs on GitHub, wait until the run succeeds, " +
                    "then restart this build. It will check the finished release."
            } else {
                "Do not simply re-run. Follow the instructions in the failed step of the GitHub run."
            }
            fail("Release run for $repo $versionToRelease concluded '$conclusion'. See $runUrl. $advice")
        }
    }
}

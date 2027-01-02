import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { chmod, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  REQUIRED_MONITOR_FILES,
  STRIPPED_ENV_VARS,
  buildIsolatedAppEnv,
  inspectLiveAppUI,
  verifyReleasePackage,
} from '../../scripts/testing/release-package-verifier.mjs'

const cliPath = fileURLToPath(new URL('../../scripts/testing/verify-release-package.mjs', import.meta.url))

function sha256Buffer(buf) {
  return createHash('sha256').update(buf).digest('hex')
}

const FAKE_NODE_C = String.raw`
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#ifndef FAKE_NODE_VERSION
#define FAKE_NODE_VERSION "v22.22.2"
#endif

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int sig) { (void)sig; g_stop = 1; }

int main(int argc, char **argv) {
  if (argc >= 2 && strcmp(argv[1], "--version") == 0) {
    printf("%s\n", FAKE_NODE_VERSION);
    return 0;
  }
  if (argc >= 3 && strcmp(argv[2], "setup-rpc") == 0) {
    char buf[4096];
    while (read(STDIN_FILENO, buf, sizeof(buf)) > 0) {}
    printf("{\"ok\":true,\"harnesses\":[]}\n");
    return 0;
  }
  const char *sock_path = NULL;
  for (int i = 1; i + 1 < argc; i++) {
    if (strcmp(argv[i], "--socket") == 0) {
      sock_path = argv[i + 1];
    }
  }
  if (!sock_path) return 2;

  signal(SIGTERM, on_sig);
  signal(SIGINT, on_sig);

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return 3;
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  if (strlen(sock_path) >= sizeof(addr.sun_path)) return 4;
  strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
  unlink(sock_path);
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) return 5;
  chmod(sock_path, 0600);
  if (listen(fd, 8) != 0) return 6;

  while (!g_stop) {
    fd_set rfds;
    FD_ZERO(&rfds);
    FD_SET(fd, &rfds);
    struct timeval tv = { 0, 50000 };
    int rc = select(fd + 1, &rfds, NULL, NULL, &tv);
    if (rc > 0 && FD_ISSET(fd, &rfds)) {
      int cfd = accept(fd, NULL, NULL);
      if (cfd >= 0) {
        char buf[1024];
        while (read(cfd, buf, sizeof(buf)) > 0) {}
        close(cfd);
      }
    }
  }
  close(fd);
#ifndef LEAK_SOCKET_ON_EXIT
  unlink(sock_path);
#endif
  return 0;
}
`

const FAKE_APP_C = String.raw`
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef EMBED_FORBIDDEN_STRING
static const char *g_forbidden_marker = EMBED_FORBIDDEN_STRING;
#endif

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int sig) { (void)sig; g_stop = 1; }

static void parent_dir(char *path) {
  char *slash = strrchr(path, '/');
  if (slash && slash != path) *slash = '\0';
}

static void json_escape(FILE *f, const char *s) {
  fputc('"', f);
  for (; *s; s++) {
    if (*s == '"' || *s == '\\') fputc('\\', f);
    fputc(*s, f);
  }
  fputc('"', f);
}

int main(int argc, char **argv) {
#ifdef EMBED_FORBIDDEN_STRING
  if (argc == 99999) puts(g_forbidden_marker);
#endif
  const char *profile_dir = NULL;
  const char *project_path = NULL;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--profile") == 0 && i + 1 < argc) {
      profile_dir = argv[++i];
    } else if (strcmp(argv[i], "--project") == 0 && i + 1 < argc) {
      project_path = argv[++i];
#ifdef ACCEPT_FORBIDDEN_SCENARIO_FLAG
    } else if (strcmp(argv[i], "--scenario") == 0) {
      return 0;
#endif
    } else if (strncmp(argv[i], "--", 2) == 0) {
      fprintf(stderr, "Unknown or retired option: %s\n", argv[i]);
      return 1;
    }
  }
  if (!profile_dir) return 0;

  char raw_exec[PATH_MAX];
  uint32_t size = sizeof(raw_exec);
  if (_NSGetExecutablePath(raw_exec, &size) != 0) return 10;
  char exec_path[PATH_MAX];
  if (!realpath(raw_exec, exec_path)) strncpy(exec_path, raw_exec, sizeof(exec_path) - 1);

  char bundle_path[PATH_MAX];
  strncpy(bundle_path, exec_path, sizeof(bundle_path) - 1);
  bundle_path[sizeof(bundle_path) - 1] = '\0';
  parent_dir(bundle_path); // MacOS
  parent_dir(bundle_path); // Contents
  parent_dir(bundle_path); // AgentDeck.app

  mkdir(profile_dir, 0700);
  char resolved_profile[PATH_MAX];
  if (!realpath(profile_dir, resolved_profile)) strncpy(resolved_profile, profile_dir, sizeof(resolved_profile) - 1);

  char home_dir[PATH_MAX];
  snprintf(home_dir, sizeof(home_dir), "%s/home", resolved_profile);
  mkdir(home_dir, 0700);

  char monitor_dir[PATH_MAX];
  snprintf(monitor_dir, sizeof(monitor_dir), "%s/agent-monitor", resolved_profile);
  mkdir(monitor_dir, 0700);

  char host_script[PATH_MAX];
  snprintf(host_script, sizeof(host_script), "%s/agentdeck-monitor-host.mjs", monitor_dir);
  FILE *hf = fopen(host_script, "w");
  if (hf) { fputs("// synced host\n", hf); fclose(hf); }

  char run_dir[PATH_MAX];
  char sock_path[PATH_MAX];
  snprintf(run_dir, sizeof(run_dir), "/tmp/ad-vtest-%d", (int)getpid());
  mkdir(run_dir, 0700);
  chmod(run_dir, 0700);
  snprintf(sock_path, sizeof(sock_path), "%s/ingest.sock", run_dir);

  char bundled_node[PATH_MAX];
  snprintf(bundled_node, sizeof(bundled_node), "%s/Contents/Resources/agent-monitor/runtime/bin/node", bundle_path);

  pid_t child_pid = 0;
  const char *node_to_exec = bundled_node;
#ifdef FORCE_EXTERNAL_NODE_EXEC
  node_to_exec = FORCE_EXTERNAL_NODE_EXEC;
#endif
#ifndef SKIP_MONITOR_SPAWN
  child_pid = fork();
  if (child_pid == 0) {
    char *child_argv[] = { (char *)node_to_exec, host_script, (char *)"daemon", (char *)"--socket", sock_path, NULL };
    execv(node_to_exec, child_argv);
    _exit(127);
  }
#endif

  char instance_path[PATH_MAX];
  snprintf(instance_path, sizeof(instance_path), "%s/instance.json", resolved_profile);
  char tmp_instance[PATH_MAX];
  snprintf(tmp_instance, sizeof(tmp_instance), "%s/instance.json.tmp", resolved_profile);

  const char *reported_bundle = bundle_path;
#ifdef FORCE_BAD_BUNDLE_PATH
  reported_bundle = FORCE_BAD_BUNDLE_PATH;
#endif

  FILE *f = fopen(tmp_instance, "w");
  if (!f) return 11;
  fprintf(f, "{\n");
  fprintf(f, "  \"schemaVersion\": 1,\n");
  fprintf(f, "  \"runID\": \"test-run-%d\",\n", (int)getpid());
  fprintf(f, "  \"pid\": %d,\n", (int)getpid());
  fprintf(f, "  \"processStartTimestamp\": %ld,\n", (long)time(NULL));
  fprintf(f, "  \"bundlePath\": "); json_escape(f, reported_bundle); fprintf(f, ",\n");
  fprintf(f, "  \"executablePath\": "); json_escape(f, exec_path); fprintf(f, ",\n");
  fprintf(f, "  \"profileDirectory\": "); json_escape(f, resolved_profile); fprintf(f, ",\n");
  if (project_path) {
    fprintf(f, "  \"projectPath\": "); json_escape(f, project_path); fprintf(f, ",\n");
  }
  fprintf(f, "  \"socketPath\": "); json_escape(f, sock_path); fprintf(f, ",\n");
  fprintf(f, "  \"monitorRuntimeDirectory\": "); json_escape(f, monitor_dir); fprintf(f, ",\n");
  fprintf(f, "  \"monitorHomeDirectory\": "); json_escape(f, home_dir); fprintf(f, ",\n");
  fprintf(f, "  \"userDefaultsSuiteName\": \"org.agentdeck.profile.test-%d\",\n", (int)getpid());
  if (child_pid > 0) {
    fprintf(f, "  \"monitorChildPID\": %d,\n", (int)child_pid);
    fprintf(f, "  \"monitorChildExecutablePath\": "); json_escape(f, node_to_exec); fprintf(f, ",\n");
  }
  fprintf(f, "  \"createdResources\": {\n");
  fprintf(f, "    \"socketFile\": "); json_escape(f, sock_path); fprintf(f, ",\n");
  fprintf(f, "    \"temporaryDirectories\": ["); json_escape(f, run_dir); fprintf(f, "],\n");
  fprintf(f, "    \"instanceFile\": "); json_escape(f, instance_path); fprintf(f, "\n");
  fprintf(f, "  },\n");
  fprintf(f, "  \"startedAt\": \"2027-01-01T00:00:00Z\"\n");
  fprintf(f, "}\n");
  fclose(f);
  rename(tmp_instance, instance_path);

  signal(SIGTERM, on_sig);
  signal(SIGINT, on_sig);
  while (!g_stop) {
    usleep(20000);
  }

#ifndef LEAK_ON_SHUTDOWN
  if (child_pid > 0) {
    kill(child_pid, SIGTERM);
    waitpid(child_pid, NULL, 0);
  }
  unlink(sock_path);
  rmdir(run_dir);
  unlink(instance_path);
#endif
  return 0;
}
`

async function compileStub(dir, name, source, extraFlags = []) {
  const srcPath = join(dir, `${name}.c`)
  const outPath = join(dir, name)
  await writeFile(srcPath, source, 'utf8')
  const res = spawnSync('/usr/bin/cc', ['-O1', ...extraFlags, srcPath, '-o', outPath], {
    encoding: 'utf8',
  })
  assert.equal(res.status, 0, `cc failed for ${name}: ${res.stderr}`)
  return outPath
}

function buildInfoPlist({
  bundleId = 'org.agentdeck.t3control',
  version = '0.7.0',
  build = '233',
} = {}) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key>
  <string>AgentDeck</string>
  <key>CFBundleExecutable</key>
  <string>AgentDeck</string>
  <key>CFBundleIconFile</key>
  <string>AgentDeck.icns</string>
  <key>CFBundleIdentifier</key>
  <string>${bundleId}</string>
  <key>CFBundleName</key>
  <string>AgentDeck</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${version}</string>
  <key>CFBundleVersion</key>
  <string>${build}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
`
}

async function createCandidateZip(dir, opts = {}) {
  const {
    zipName = 'AgentDeck-v0.7.0-macos-arm64.zip',
    bundleId = 'org.agentdeck.t3control',
    version = '0.7.0',
    build = '233',
    nodeVersion = process.version,
    omitResources = [],
    sign = true,
    beforeSign = null,
    tamperAfterSign = null,
    appCompileFlags = [],
    nodeCompileFlags = [],
    extraFiles = {},
    symlinkEscape = false,
  } = opts

  const buildDir = join(dir, 'fixture-build')
  const appDir = join(buildDir, 'AgentDeck.app')
  const contentsDir = join(appDir, 'Contents')
  const macosDir = join(contentsDir, 'MacOS')
  const resourcesDir = join(contentsDir, 'Resources')
  const monitorDir = join(resourcesDir, 'agent-monitor')
  const nodeDir = join(monitorDir, 'runtime/bin')

  await mkdir(macosDir, { recursive: true })
  await mkdir(nodeDir, { recursive: true })

  const appBin = await compileStub(buildDir, 'app-stub', FAKE_APP_C, appCompileFlags)
  const nodeBin = await compileStub(buildDir, 'node-stub', FAKE_NODE_C, [
    `-DFAKE_NODE_VERSION="${nodeVersion}"`,
    ...nodeCompileFlags,
  ])

  const appTarget = join(macosDir, 'AgentDeck')
  await writeFile(appTarget, await readFile(appBin))
  await chmod(appTarget, 0o755)

  await writeFile(join(contentsDir, 'Info.plist'), buildInfoPlist({ bundleId, version, build }), 'utf8')

  if (!omitResources.includes('AgentDeck.icns')) {
    await writeFile(join(resourcesDir, 'AgentDeck.icns'), Buffer.from('icns-fixture-data'))
  }

  for (const rel of REQUIRED_MONITOR_FILES) {
    if (omitResources.includes(rel)) continue
    const full = join(monitorDir, rel)
    await mkdir(dirname(full), { recursive: true })
    await writeFile(full, `// fixture ${rel}\n`, 'utf8')
    if (rel === 'agentdeck-monitor-host.mjs' || rel === 'bin/agent-monitor.js') {
      await chmod(full, 0o755)
    }
  }

  if (!omitResources.includes('runtime/bin/node')) {
    const nodeTarget = join(nodeDir, 'node')
    await writeFile(nodeTarget, await readFile(nodeBin))
    await chmod(nodeTarget, 0o755)
  }

  if (symlinkEscape) {
    const outsideFile = join(dir, 'outside-repo-file.js')
    await writeFile(outsideFile, 'export const leaked = true\n', 'utf8')
    await symlink(outsideFile, join(monitorDir, 'escaped-link.js'))
  }

  for (const [rel, content] of Object.entries(extraFiles)) {
    const full = join(contentsDir, rel)
    await mkdir(dirname(full), { recursive: true })
    await writeFile(full, content, 'utf8')
  }

  if (typeof beforeSign === 'function') {
    await beforeSign(appDir)
  }

  if (sign) {
    const nodeTarget = join(nodeDir, 'node')
    if (!omitResources.includes('runtime/bin/node')) {
      const signNode = spawnSync('/usr/bin/codesign', ['--force', '--sign', '-', nodeTarget], {
        encoding: 'utf8',
      })
      assert.equal(signNode.status, 0, signNode.stderr)
    }
    const signApp = spawnSync('/usr/bin/codesign', ['--force', '--deep', '--sign', '-', appDir], {
      encoding: 'utf8',
    })
    assert.equal(signApp.status, 0, signApp.stderr)
  }

  if (typeof tamperAfterSign === 'function') {
    await tamperAfterSign(appDir)
  }

  const zipPath = join(dir, zipName)
  const zipRes = spawnSync(
    '/usr/bin/ditto',
    ['-c', '-k', '--sequesterRsrc', '--keepParent', appDir, zipPath],
    { encoding: 'utf8' },
  )
  assert.equal(zipRes.status, 0, zipRes.stderr)

  const zipSha256 = sha256Buffer(await readFile(zipPath))
  const sha256File = join(dir, 'SHA256SUMS.txt')
  await writeFile(sha256File, `${zipSha256}  ${zipName}\n`, 'utf8')

  return { zipPath, zipSha256, sha256File, zipName }
}

async function writeMinimalZip(dir, name = 'AgentDeck-v0.7.0-macos-arm64.zip') {
  const payloadDir = join(dir, 'src-payload')
  await mkdir(payloadDir, { recursive: true })
  await writeFile(join(payloadDir, 'placeholder.txt'), 'placeholder\n', 'utf8')
  const zipPath = join(dir, name)
  const res = spawnSync('/usr/bin/ditto', ['-c', '-k', '--sequesterRsrc', payloadDir, zipPath], {
    encoding: 'utf8',
  })
  assert.equal(res.status, 0, res.stderr)
  const zipSha256 = sha256Buffer(await readFile(zipPath))
  return { zipPath, zipSha256 }
}

// --- Slice 1: Env Isolation + Source & SHA-256 ---

test('buildIsolatedAppEnv strips repo-override variables and locks PATH to system directories', () => {
  const dirtyEnv = {
    HOME: '/Users/example',
    USER: 'example',
    TMPDIR: '/tmp',
    PATH: '/opt/homebrew/bin:/Users/example/.fnm/bin:/usr/bin:/bin',
    AGENTDECK_NODE: '/opt/homebrew/bin/node',
    AGENTDECK_MONITOR_BUNDLE_DIR: '/repo/Vendor/agent-monitor',
    AGENTDECK_UPDATE_REPO: 'evil/repo',
    AGENT_MONITOR_DISABLED: '1',
    AGENT_MONITOR_SOCKET: '/Users/example/.agent-monitor/ingest.sock',
    AGENTDECK_PROJECT: '/Users/example/personal-repo',
    CODEX_HOME: '/Users/example/.codex',
    CLAUDE_CONFIG_DIR: '/Users/example/.claude',
    T3CODE_HOME: '/Users/example/.t3',
  }

  const clean = buildIsolatedAppEnv(dirtyEnv)

  for (const key of STRIPPED_ENV_VARS) {
    assert.equal(Object.prototype.hasOwnProperty.call(clean, key), false, `expected ${key} to be stripped`)
  }
  assert.equal(clean.PATH, '/usr/bin:/bin:/usr/sbin:/sbin')
  assert.equal(clean.HOME, '/Users/example')
})

test('verifyReleasePackage fails at source_and_sha256 when expected SHA-256 does not match and records candidate metadata', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-sha-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, zipSha256 } = await writeMinimalZip(dir)
  const wrongSha = '0'.repeat(64)

  const report = await verifyReleasePackage({
    zipPath,
    commit: 'deadbeef1234567890',
    source: 'github-actions-run:999',
    expectedSource: 'github-actions-run:999',
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    expectedSha256: wrongSha,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'source_and_sha256')
  assert.equal(report.candidate.commit, 'deadbeef1234567890')
  assert.equal(report.candidate.source, 'github-actions-run:999')
  assert.equal(report.candidate.zipSha256, zipSha256)
  assert.equal(report.candidate.expectedVersion, '0.7.0')
  assert.equal(report.candidate.expectedBuild, '233')

  const step = report.steps.find(s => s.id === 'source_and_sha256')
  assert.ok(step)
  assert.equal(step.status, 'failed')
  assert.equal(step.expected.zipSha256, wrongSha)
  assert.equal(step.actual.zipSha256, zipSha256)
  assert.match(step.message, /SHA-256/i)
})

test('verifyReleasePackage fails at source_and_sha256 when expected source does not match', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-src-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, zipSha256 } = await writeMinimalZip(dir)

  const report = await verifyReleasePackage({
    zipPath,
    commit: 'abc1234',
    source: 'local-unsigned-drop',
    expectedSource: 'github-actions-run:42',
    expectedSha256: zipSha256,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'source_and_sha256')
  const step = report.steps.find(s => s.id === 'source_and_sha256')
  assert.equal(step.status, 'failed')
  assert.equal(step.expected.source, 'github-actions-run:42')
  assert.equal(step.actual.source, 'local-unsigned-drop')
  assert.match(step.message, /source/i)
})

test('verifyReleasePackage fails at source_and_sha256 when SHA256SUMS.txt disagrees with ZIP hash', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-sums-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const zipName = 'AgentDeck-v0.7.0-macos-arm64.zip'
  const { zipPath, zipSha256 } = await writeMinimalZip(dir, zipName)
  const shaFile = join(dir, 'SHA256SUMS.txt')
  await writeFile(shaFile, `${'f'.repeat(64)}  ${zipName}\n`, 'utf8')

  const report = await verifyReleasePackage({
    zipPath,
    sha256File: shaFile,
    source: 'local-dry-run',
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'source_and_sha256')
  const step = report.steps.find(s => s.id === 'source_and_sha256')
  assert.equal(step.expected.zipSha256, 'f'.repeat(64))
  assert.equal(step.actual.zipSha256, zipSha256)
})

// --- Slice 2: Extract, Code Signature, Info.plist, Bundle Resources ---

test('verifyReleasePackage fails at verify_codesign when bundle is tampered after signing', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-sig-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    tamperAfterSign: async appDir => {
      await writeFile(
        join(appDir, 'Contents/Resources/agent-monitor/agentdeck-monitor-host.mjs'),
        '// tampered payload\n',
        'utf8',
      )
    },
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_codesign')
  const step = report.steps.find(s => s.id === 'verify_codesign')
  assert.equal(step.status, 'failed')
  assert.match(step.message, /signature|codesign/i)
})

test('verifyReleasePackage fails at verify_info_plist when version or build number mismatches', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-ver-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    version: '0.7.0',
    build: '233',
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.8.0',
    expectedBuild: '234',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_info_plist')
  assert.equal(report.candidate.actualVersion, '0.7.0')
  assert.equal(report.candidate.actualBuild, '233')
  const step = report.steps.find(s => s.id === 'verify_info_plist')
  assert.equal(step.status, 'failed')
  assert.equal(step.expected.version, '0.8.0')
  assert.equal(step.actual.version, '0.7.0')
  assert.equal(step.expected.build, '234')
  assert.equal(step.actual.build, '233')
})

test('verifyReleasePackage fails at verify_bundle_resources when required agent-monitor files or runtime/bin/node are missing', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-res-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    omitResources: ['agentdeck-monitor-host.mjs', 'runtime/bin/node'],
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_bundle_resources')
  const step = report.steps.find(s => s.id === 'verify_bundle_resources')
  assert.equal(step.status, 'failed')
  assert.ok(Array.isArray(step.actual.missing))
  assert.ok(step.actual.missing.some(p => p.includes('agentdeck-monitor-host.mjs')))
  assert.ok(step.actual.missing.some(p => p.includes('runtime/bin/node')))
})

test('verifyReleasePackage rejects a bundle symlink escaping outside the extracted app', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-sym-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    symlinkEscape: true,
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.ok(
    report.failedStep === 'verify_codesign' || report.failedStep === 'verify_bundle_resources',
    `expected verify_codesign or verify_bundle_resources, got ${report.failedStep}`,
  )
})

test('verifyReleasePackage fails at verify_bundle_resources when monitor entrypoint is not executable', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-exec-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    beforeSign: async appDir => {
      await chmod(join(appDir, 'Contents/Resources/agent-monitor/agentdeck-monitor-host.mjs'), 0o644)
    },
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_bundle_resources')
  const step = report.steps.find(s => s.id === 'verify_bundle_resources')
  assert.equal(step.status, 'failed')
  assert.ok(step.actual.nonExecutable.some(p => p.includes('agentdeck-monitor-host.mjs')))
})

// --- Slice 3: Bundled Node Validation & Version Parity + Zero Test-Hook Exclusion ---

test('verifyReleasePackage fails at verify_bundled_node when bundled Node version mismatches test runner Node version', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-nodever-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    nodeVersion: 'v22.14.0',
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    expectedNodeVersion: 'v22.22.2',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_bundled_node')
  assert.equal(report.candidate.bundledNodeVersion, '22.14.0')
  const step = report.steps.find(s => s.id === 'verify_bundled_node')
  assert.equal(step.status, 'failed')
  assert.equal(step.expected.nodeVersion, '22.22.2')
  assert.equal(step.actual.nodeVersion, '22.14.0')
  assert.match(step.message, /version|mismatch/i)
})

test('verifyReleasePackage fails at verify_bundled_node when bundled Node is below minimum 22.5.0', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-nodemin-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    nodeVersion: 'v22.4.0',
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    expectedNodeVersion: 'v22.4.0',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_bundled_node')
  const step = report.steps.find(s => s.id === 'verify_bundled_node')
  assert.equal(step.status, 'failed')
  assert.match(step.message, /22\.5/)
})

test('verifyReleasePackage fails at verify_bundled_node when bundled Node links non-system dylibs', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-dylib-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  // Compile a tiny real dylib outside /System/Library and /usr/lib to trigger real otool -L failure.
  const dylibSrc = join(dir, 'extra.c')
  const dylibPath = join(dir, 'libextra_fixture.dylib')
  await writeFile(dylibSrc, 'int extra_fixture_fn(void) { return 42; }\n', 'utf8')
  const ccLib = spawnSync(
    '/usr/bin/cc',
    ['-dynamiclib', '-install_name', dylibPath, dylibSrc, '-o', dylibPath],
    { encoding: 'utf8' },
  )
  assert.equal(ccLib.status, 0, ccLib.stderr)

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    nodeVersion: process.version,
    nodeCompileFlags: [dylibPath],
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_bundled_node')
  const step = report.steps.find(s => s.id === 'verify_bundled_node')
  assert.equal(step.status, 'failed')
  assert.ok(step.actual.disallowedDylibs.some(d => d.includes('libextra_fixture.dylib')))
})

test('verifyReleasePackage fails at verify_no_test_hooks when release binary accepts forbidden --scenario CLI flag', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-flag-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    appCompileFlags: ['-DACCEPT_FORBIDDEN_SCENARIO_FLAG'],
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_no_test_hooks')
  const step = report.steps.find(s => s.id === 'verify_no_test_hooks')
  assert.equal(step.status, 'failed')
  assert.ok(
    step.actual.acceptedFlags.includes('--scenario') || step.actual.binaryMatches.includes('--scenario'),
  )
})

test('verifyReleasePackage fails at verify_no_test_hooks when binary embeds forbidden mock-host symbol', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-symhook-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    appCompileFlags: ['-DEMBED_FORBIDDEN_STRING="MockHostRouter"'],
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_no_test_hooks')
  const step = report.steps.find(s => s.id === 'verify_no_test_hooks')
  assert.equal(step.status, 'failed')
  assert.ok(step.actual.binaryMatches.includes('MockHostRouter'))
})

test('verifyReleasePackage fails at verify_no_test_hooks when bundle packages preset-sessions or mock-host resources', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-preset-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    extraFiles: {
      'Resources/preset-sessions.json': '[]\n',
    },
  })

  const report = await verifyReleasePackage({
    zipPath,
    sha256File,
    expectedVersion: '0.7.0',
    expectedBuild: '233',
    skipRuntime: true,
  })

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_no_test_hooks')
  const step = report.steps.find(s => s.id === 'verify_no_test_hooks')
  assert.equal(step.status, 'failed')
  assert.ok(step.actual.forbiddenFiles.some(f => f.includes('preset-sessions.json')))
})

// --- Slice 4: Isolated Runtime Lifecycle (Origin, UI Health, Monitor Socket, Clean Shutdown) ---

function healthyStubUIInspector({ pid, appPath }) {
  return {
    ok: true,
    registeredBundlePath: appPath,
    pid,
    hasMenuBarStatusItem: true,
    hasDashboardWindow: true,
    windowCount: 2,
  }
}

function isPidAlive(pid) {
  if (!pid || pid <= 0) return false
  try {
    process.kill(pid, 0)
    return true
  } catch (err) {
    return err?.code === 'EPERM'
  }
}

test('verifyReleasePackage passes full static + runtime lifecycle and cleans up all per-run processes and resources', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-happy-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const personalPrefsGuard = join(dir, 'fake-personal-preferences.json')
  await writeFile(personalPrefsGuard, '{"owner":"daily-user"}\n', 'utf8')

  const { zipPath, zipSha256, sha256File } = await createCandidateZip(dir, {
    version: '0.7.0',
    build: '233',
    nodeVersion: process.version,
  })

  const report = await verifyReleasePackage(
    {
      zipPath,
      sha256File,
      commit: '8e91bd1efb16383a3b843fa1f450ba2b24a87bbe',
      source: 'local-dry-run',
      expectedSource: 'local-dry-run',
      expectedVersion: '0.7.0',
      expectedBuild: '233',
      timeoutMs: 8000,
      shutdownTimeoutMs: 5000,
      personalPathsToGuard: [personalPrefsGuard],
    },
    { inspectUI: healthyStubUIInspector },
  )

  assert.equal(report.ok, true, JSON.stringify(report, null, 2))
  assert.equal(report.failedStep, null)
  assert.equal(report.candidate.commit, '8e91bd1efb16383a3b843fa1f450ba2b24a87bbe')
  assert.equal(report.candidate.zipSha256, zipSha256)
  assert.equal(report.candidate.actualVersion, '0.7.0')
  assert.equal(report.candidate.actualBuild, '233')
  assert.equal(report.candidate.bundledNodeVersion, process.version.replace(/^v/, ''))

  const expectedStepIds = [
    'source_and_sha256',
    'extract_zip',
    'verify_codesign',
    'verify_info_plist',
    'verify_bundle_resources',
    'verify_bundled_node',
    'verify_no_test_hooks',
    'launch_isolated_app',
    'verify_process_origin',
    'verify_ui_health',
    'verify_bundled_monitor',
    'verify_clean_shutdown',
  ]
  assert.deepEqual(
    report.steps.map(s => s.id),
    expectedStepIds,
  )
  assert.ok(report.steps.every(s => s.status === 'passed'))

  const monitorStep = report.steps.find(s => s.id === 'verify_bundled_monitor')
  assert.equal(monitorStep.actual.socketHandshakeOk, true)
  assert.equal(monitorStep.actual.setupRpcOk, true)

  const shutdownStep = report.steps.find(s => s.id === 'verify_clean_shutdown')
  assert.equal(isPidAlive(shutdownStep.diagnostics.appPid), false)
  assert.equal(isPidAlive(shutdownStep.diagnostics.monitorChildPid), false)
  assert.equal(await readFile(personalPrefsGuard, 'utf8'), '{"owner":"daily-user"}\n')
})

test('verifyReleasePackage fails at verify_process_origin when instance identity claims a different bundle origin', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-origin-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    appCompileFlags: ['-DFORCE_BAD_BUNDLE_PATH="/Applications/AgentDeck.app"'],
  })

  const report = await verifyReleasePackage(
    {
      zipPath,
      sha256File,
      expectedVersion: '0.7.0',
      expectedBuild: '233',
      timeoutMs: 600,
    },
    { inspectUI: healthyStubUIInspector },
  )

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_process_origin')
  const step = report.steps.find(s => s.id === 'verify_process_origin')
  assert.equal(step.status, 'failed')
  assert.equal(step.actual.reportedBundlePath, '/Applications/AgentDeck.app')
  const launchStep = report.steps.find(s => s.id === 'launch_isolated_app')
  assert.equal(isPidAlive(launchStep.actual.pid), false, 'app process must be terminated on failure')
})

test('verifyReleasePackage fails at verify_ui_health when menu bar or dashboard window is unavailable', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-ui-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir)

  const report = await verifyReleasePackage(
    {
      zipPath,
      sha256File,
      expectedVersion: '0.7.0',
      expectedBuild: '233',
      timeoutMs: 600,
    },
    {
      inspectUI: ({ pid, appPath }) => ({
        ok: false,
        registeredBundlePath: appPath,
        pid,
        hasMenuBarStatusItem: false,
        hasDashboardWindow: false,
        windowCount: 0,
        reason: 'Menu bar status item and dashboard window not found',
      }),
    },
  )

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_ui_health')
  const launchStep = report.steps.find(s => s.id === 'launch_isolated_app')
  assert.equal(isPidAlive(launchStep.actual.pid), false, 'app process must be terminated on UI failure')
})

test('verifyReleasePackage fails at verify_bundled_monitor when monitor child fails to start', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-nomon-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    appCompileFlags: ['-DSKIP_MONITOR_SPAWN'],
  })

  const report = await verifyReleasePackage(
    {
      zipPath,
      sha256File,
      expectedVersion: '0.7.0',
      expectedBuild: '233',
      timeoutMs: 1200,
    },
    { inspectUI: healthyStubUIInspector },
  )

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_bundled_monitor')
  const launchStep = report.steps.find(s => s.id === 'launch_isolated_app')
  assert.equal(isPidAlive(launchStep.actual.pid), false, 'app process must be terminated on monitor failure')
})

test('verifyReleasePackage fails at verify_bundled_monitor when monitor child runs an external non-bundled Node binary', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-extnode-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const externalNode = await compileStub(dir, 'external-node', FAKE_NODE_C, [
    `-DFAKE_NODE_VERSION="${process.version}"`,
  ])

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    appCompileFlags: [`-DFORCE_EXTERNAL_NODE_EXEC="${externalNode}"`],
  })

  const report = await verifyReleasePackage(
    {
      zipPath,
      sha256File,
      expectedVersion: '0.7.0',
      expectedBuild: '233',
      timeoutMs: 4000,
    },
    { inspectUI: healthyStubUIInspector },
  )

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_bundled_monitor')
  const step = report.steps.find(s => s.id === 'verify_bundled_monitor')
  assert.match(step.message, /bundled Node|executable/i)
  const launchStep = report.steps.find(s => s.id === 'launch_isolated_app')
  assert.equal(isPidAlive(launchStep.actual.pid), false)
})

test('verifyReleasePackage fails at verify_clean_shutdown when child process or socket leaks after SIGTERM and force-reaps leftovers', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-leak-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    appCompileFlags: ['-DLEAK_ON_SHUTDOWN'],
  })

  const report = await verifyReleasePackage(
    {
      zipPath,
      sha256File,
      expectedVersion: '0.7.0',
      expectedBuild: '233',
      timeoutMs: 5000,
      shutdownTimeoutMs: 1200,
    },
    { inspectUI: healthyStubUIInspector },
  )

  assert.equal(report.ok, false)
  assert.equal(report.failedStep, 'verify_clean_shutdown')
  const step = report.steps.find(s => s.id === 'verify_clean_shutdown')
  assert.equal(step.status, 'failed')
  assert.ok(step.actual.monitorChildAlive || step.actual.socketStillExists || step.actual.instanceFileStillExists)
  // Verifier must force-reap the leaked monitor child in finally so zero orphans remain.
  assert.equal(isPidAlive(step.diagnostics.monitorChildPid), false)
})

// --- Slice 5: CLI Entrypoint ---

test('verify-release-package CLI handles --help (exit 0) and missing/unknown arguments (exit 2)', () => {
  const helpRes = spawnSync(process.execPath, [cliPath, '--help'], { encoding: 'utf8' })
  assert.equal(helpRes.status, 0, helpRes.stderr)
  assert.match(helpRes.stdout, /--zip/)

  const missingZip = spawnSync(process.execPath, [cliPath, '--json'], { encoding: 'utf8' })
  assert.equal(missingZip.status, 2)

  const unknownFlag = spawnSync(process.execPath, [cliPath, '--unknown-flag'], { encoding: 'utf8' })
  assert.equal(unknownFlag.status, 2)
})

test('verify-release-package CLI exits 0 on valid candidate and writes structured JSON report', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-cli-ok-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, zipSha256, sha256File } = await createCandidateZip(dir, {
    version: '0.7.0',
    build: '233',
  })
  const reportOut = join(dir, 'out/verify-report.json')

  const res = spawnSync(
    process.execPath,
    [
      cliPath,
      '--zip', zipPath,
      '--sha256-file', sha256File,
      '--commit', '8e91bd1',
      '--source', 'local-dry-run',
      '--expected-source', 'local-dry-run',
      '--expected-version', '0.7.0',
      '--expected-build', '233',
      '--skip-runtime',
      '--json',
      '--report-out', reportOut,
    ],
    { encoding: 'utf8' },
  )

  assert.equal(res.status, 0, res.stderr + res.stdout)
  const stdoutReport = JSON.parse(res.stdout)
  const fileReport = JSON.parse(await readFile(reportOut, 'utf8'))
  assert.deepEqual(stdoutReport, fileReport)
  assert.equal(fileReport.ok, true)
  assert.equal(fileReport.candidate.commit, '8e91bd1')
  assert.equal(fileReport.candidate.zipSha256, zipSha256)
  assert.equal(fileReport.candidate.source, 'local-dry-run')
})

test('verify-release-package CLI exits 1 on verification failure and still writes failing step report', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-rel-cli-fail-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { zipPath, sha256File } = await createCandidateZip(dir, {
    version: '0.7.0',
    build: '233',
  })
  const reportOut = join(dir, 'fail-report.json')

  const res = spawnSync(
    process.execPath,
    [
      cliPath,
      '--zip', zipPath,
      '--sha256-file', sha256File,
      '--expected-version', '9.9.9',
      '--skip-runtime',
      '--json',
      '--report-out', reportOut,
    ],
    { encoding: 'utf8' },
  )

  assert.equal(res.status, 1)
  const fileReport = JSON.parse(await readFile(reportOut, 'utf8'))
  assert.equal(fileReport.ok, false)
  assert.equal(fileReport.failedStep, 'verify_info_plist')
})

// --- Regression Tests: inspectLiveAppUI LaunchServices fallback on macOS 26 CI ---

test('inspectLiveAppUI falls back to NSRunningApplication bundleURL when lsappinfo returns null on CI', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-ui-probe-nsapp-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const appPath = join(dir, 'AgentDeck.app')
  await mkdir(join(appPath, 'Contents/MacOS'), { recursive: true })

  const exec = (cmd, args) => {
    if (cmd === '/usr/bin/lsappinfo') {
      return { status: 0, stdout: '', stderr: '' }
    }
    if (cmd === '/usr/bin/osascript') {
      return {
        status: 0,
        stdout: JSON.stringify({
          windows: [{ layer: 0, name: 'AgentDeck', onscreen: true, width: 1024, height: 686 }],
          app: {
            bundlePath: appPath,
            executablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
            activationPolicy: 1,
          },
        }),
        stderr: '',
      }
    }
    if (cmd === '/usr/bin/python3') {
      return {
        status: 0,
        stdout: JSON.stringify({ trusted: true, extraMenuBarItemCount: 1, axWindowCount: 1 }),
        stderr: '',
      }
    }
    return { status: 1, stdout: '', stderr: `unexpected command ${cmd} ${args.join(' ')}` }
  }

  const result = await inspectLiveAppUI({ pid: 6285, appPath, exec })
  assert.equal(result.ok, true, result.reason ?? '')
  assert.equal(result.applicationType, 'UIElement')
  assert.equal(result.hasMenuBarStatusItem, true)
  assert.equal(result.hasDashboardWindow, true)
})

test('inspectLiveAppUI falls back to OS process executable enclosing bundle when both lsappinfo and NSRunningApplication return null', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-ui-probe-ps-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const appPath = join(dir, 'AgentDeck.app')
  const execPath = join(appPath, 'Contents/MacOS/AgentDeck')
  await mkdir(join(appPath, 'Contents/MacOS'), { recursive: true })
  await writeFile(execPath, '')

  const exec = (cmd, args = []) => {
    if (cmd === '/usr/bin/lsappinfo') {
      return { status: 0, stdout: '', stderr: '' }
    }
    if (cmd === '/usr/bin/osascript') {
      return {
        status: 0,
        stdout: JSON.stringify({
          windows: [{ layer: 0, name: 'AgentDeck', onscreen: true, width: 1024, height: 686 }],
          app: null,
        }),
        stderr: '',
      }
    }
    if (cmd === '/usr/bin/python3') {
      const script = args[1] ?? ''
      if (script.includes('proc_pidpath')) {
        return { status: 0, stdout: execPath, stderr: '' }
      }
      return {
        status: 0,
        stdout: JSON.stringify({ trusted: true, extraMenuBarItemCount: 1, axWindowCount: 1 }),
        stderr: '',
      }
    }
    return { status: 1, stdout: '', stderr: '' }
  }

  const result = await inspectLiveAppUI({ pid: 6285, appPath, exec })
  assert.equal(result.ok, true, result.reason ?? '')
  assert.equal(result.bundleSource, 'proc_pidpath')
  assert.equal(result.hasMenuBarStatusItem, true)
  assert.equal(result.hasDashboardWindow, true)
})

test('inspectLiveAppUI still rejects mismatched bundle paths from lsappinfo or NSRunningApplication', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-ui-probe-mismatch-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const expectedApp = join(dir, 'Extracted/AgentDeck.app')
  const wrongApp = join(dir, 'Applications/AgentDeck.app')
  await mkdir(join(expectedApp, 'Contents/MacOS'), { recursive: true })
  await mkdir(join(wrongApp, 'Contents/MacOS'), { recursive: true })

  // Case 1: lsappinfo reports wrong bundle path — fallback must NEVER override it.
  const wrongLsExec = (cmd, args = []) => {
    if (cmd === '/usr/bin/lsappinfo') {
      return { status: 0, stdout: `bundle path="${wrongApp}"\ntype="UIElement"\n`, stderr: '' }
    }
    if (cmd === '/usr/bin/osascript') {
      return {
        status: 0,
        stdout: JSON.stringify({
          windows: [{ layer: 0, name: 'AgentDeck', onscreen: true, width: 1024, height: 686 }],
          app: { bundlePath: expectedApp, executablePath: join(expectedApp, 'Contents/MacOS/AgentDeck'), activationPolicy: 1 },
        }),
        stderr: '',
      }
    }
    if (cmd === '/usr/bin/python3') {
      const script = args[1] ?? ''
      if (script.includes('proc_pidpath')) {
        return { status: 0, stdout: join(expectedApp, 'Contents/MacOS/AgentDeck'), stderr: '' }
      }
      return { status: 0, stdout: JSON.stringify({ trusted: true, extraMenuBarItemCount: 1, axWindowCount: 1 }), stderr: '' }
    }
    return { status: 1, stdout: '', stderr: '' }
  }
  const res1 = await inspectLiveAppUI({ pid: 6285, appPath: expectedApp, exec: wrongLsExec })
  assert.equal(res1.ok, false)
  assert.match(res1.reason, /does not match/)

  // Case 2: lsappinfo is null, NSRunningApplication reports wrong bundle path — must still reject.
  const wrongNsExec = (cmd, args = []) => {
    if (cmd === '/usr/bin/lsappinfo') return { status: 0, stdout: '', stderr: '' }
    if (cmd === '/usr/bin/osascript') {
      return {
        status: 0,
        stdout: JSON.stringify({
          windows: [{ layer: 0, name: 'AgentDeck', onscreen: true, width: 1024, height: 686 }],
          app: { bundlePath: wrongApp, executablePath: join(wrongApp, 'Contents/MacOS/AgentDeck'), activationPolicy: 1 },
        }),
        stderr: '',
      }
    }
    if (cmd === '/usr/bin/python3') {
      const script = args[1] ?? ''
      if (script.includes('proc_pidpath')) {
        return { status: 0, stdout: join(expectedApp, 'Contents/MacOS/AgentDeck'), stderr: '' }
      }
      return { status: 0, stdout: JSON.stringify({ trusted: true, extraMenuBarItemCount: 1, axWindowCount: 1 }), stderr: '' }
    }
    return { status: 1, stdout: '', stderr: '' }
  }
  const res2 = await inspectLiveAppUI({ pid: 6285, appPath: expectedApp, exec: wrongNsExec })
  assert.equal(res2.ok, false)
  assert.match(res2.reason, /does not match/)
})

test('inspectLiveAppUI tolerates macOS framework warning lines on osascript stderr alongside JSON output', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-ui-probe-stderr-noise-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const appPath = join(dir, 'AgentDeck.app')
  await mkdir(join(appPath, 'Contents/MacOS'), { recursive: true })

  const payload = JSON.stringify({
    windows: [{ layer: 0, name: 'AgentDeck', onscreen: true, width: 1024, height: 686 }],
    app: {
      bundlePath: appPath,
      executablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
      activationPolicy: 1,
    },
  })

  const exec = (cmd) => {
    if (cmd === '/usr/bin/lsappinfo') {
      return { status: 0, stdout: '', stderr: '' }
    }
    if (cmd === '/usr/bin/osascript') {
      return {
        status: 0,
        stdout: '',
        stderr: `objc[6285]: Class Foo is implemented in both /System/Library/A and /System/Library/B.\n${payload}\n`,
      }
    }
    if (cmd === '/usr/bin/python3') {
      return {
        status: 0,
        stdout: JSON.stringify({ trusted: true, extraMenuBarItemCount: 1, axWindowCount: 1 }),
        stderr: '',
      }
    }
    return { status: 1, stdout: '', stderr: '' }
  }

  const result = await inspectLiveAppUI({ pid: 6285, appPath, exec })
  assert.equal(result.ok, true, result.reason ?? '')
  assert.equal(result.bundleSource, 'NSRunningApplication')
  assert.equal(result.hasDashboardWindow, true)
})

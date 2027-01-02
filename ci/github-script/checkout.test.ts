import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import {
  access,
  lstat,
  mkdir,
  mkdtemp,
  readFile,
  readlink,
  rm,
  writeFile,
} from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { promisify } from 'node:util'
import checkout, { type CheckoutProps } from './checkout.ts'

const execFileAsync = promisify(execFile)

async function git(cwd: string, ...args: string[]): Promise<string> {
  const { stdout } = await execFileAsync('git', args, {
    cwd,
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
  })
  return stdout.trim()
}

interface FixtureRepo {
  root: string
  workspace: string
  origin: string
  pinnedA: string
  pinnedB: string
  targetSha: string
  mergedSha: string
  pinBumpSha: string
  conflictingPinBumpSha: string
}

async function createFixtureRepo(): Promise<FixtureRepo> {
  const root = await mkdtemp(join(tmpdir(), 'nixpkgs-checkout-test-'))
  const origin = join(root, 'origin.git')
  const seed = join(root, 'seed')
  const workspace = join(root, 'workspace')

  await mkdir(origin)
  await git(origin, 'init', '--bare', '--initial-branch=master')
  await git(origin, 'config', 'uploadpack.allowFilter', 'true')
  await git(origin, 'config', 'uploadpack.allowAnySHA1InWant', 'true')

  await mkdir(seed)
  await git(seed, 'init', '--initial-branch=master')
  await git(seed, 'remote', 'add', 'origin', origin)

  // Create pinnedA commit
  await mkdir(join(seed, 'ci', 'github-script'), { recursive: true })
  await writeFile(join(seed, 'ci', 'github-script', 'stub.ts'), 'export {}\n')
  await writeFile(join(seed, 'README.md'), 'pinnedA\n')
  await git(seed, 'add', '.')
  await git(seed, 'commit', '-m', 'pinnedA')
  const pinnedA = await git(seed, 'rev-parse', 'HEAD')

  // Create pinnedB commit
  await writeFile(join(seed, 'README.md'), 'pinnedB\n')
  await git(seed, 'add', '.')
  await git(seed, 'commit', '-m', 'pinnedB')
  const pinnedB = await git(seed, 'rev-parse', 'HEAD')

  // Create target commit referencing pinnedA
  await writeFile(
    join(seed, 'ci', 'pinned.json'),
    `${JSON.stringify({ pins: { nixpkgs: { revision: pinnedA } } }, null, 2)}\n`,
  )
  await writeFile(join(seed, 'hello.txt'), 'target\n')
  await git(seed, 'add', '.')
  await git(seed, 'commit', '-m', 'target')
  const targetSha = await git(seed, 'rev-parse', 'HEAD')

  // Create merged commit (same pin as target)
  await writeFile(join(seed, 'hello.txt'), 'merged\n')
  await git(seed, 'add', '.')
  await git(seed, 'commit', '-m', 'merged')
  const mergedSha = await git(seed, 'rev-parse', 'HEAD')

  // Create a clean pin-bump commit branching off targetSha
  await git(seed, 'checkout', '-b', 'pin-bump', targetSha)
  await writeFile(
    join(seed, 'ci', 'pinned.json'),
    `${JSON.stringify({ pins: { nixpkgs: { revision: pinnedB } } }, null, 2)}\n`,
  )
  await git(seed, 'add', '.')
  await git(seed, 'commit', '-m', 'pin bump')
  const pinBumpSha = await git(seed, 'rev-parse', 'HEAD')

  // Create a conflicting pin-bump commit (mutates hello.txt differently on top of mergedSha)
  await git(seed, 'checkout', '-b', 'conflict-pin-bump', mergedSha)
  await writeFile(join(seed, 'hello.txt'), 'conflicting-change\n')
  await writeFile(
    join(seed, 'ci', 'pinned.json'),
    `${JSON.stringify({ pins: { nixpkgs: { revision: pinnedB } } }, null, 2)}\n`,
  )
  await git(seed, 'add', '.')
  await git(seed, 'commit', '-m', 'conflicting pin bump')
  const conflictingPinBumpSha = await git(seed, 'rev-parse', 'HEAD')

  // Push all refs to bare origin
  await git(seed, 'push', 'origin', '--all')

  // Simulate actions/checkout with sparse-checkout=ci/github-script and partial clone filter
  await git(
    root,
    'clone',
    '--filter=blob:none',
    '--sparse',
    '--depth=1',
    `file://${origin}`,
    workspace,
  )
  await git(workspace, 'sparse-checkout', 'set', 'ci/github-script')

  return {
    root,
    workspace,
    origin,
    pinnedA,
    pinnedB,
    targetSha,
    mergedSha,
    pinBumpSha,
    conflictingPinBumpSha,
  }
}

function createMocks(fixture: FixtureRepo) {
  const failedMessages: string[] = []
  const core = {
    setFailed(message: string) {
      failedMessages.push(message)
    },
  } as unknown as CheckoutProps['core']

  const context = {
    repo: { owner: 'NixOS', repo: 'nixpkgs' },
  } as unknown as CheckoutProps['context']

  const github = {
    rest: {
      repos: {
        async getContent({ path, ref }: { path: string; ref: string }) {
          const content = await git(fixture.origin, 'show', `${ref}:${path}`)
          return {
            data: {
              type: 'file',
              encoding: 'base64',
              content: Buffer.from(content).toString('base64'),
            },
          }
        },
        async getCommit({ ref }: { ref: string }) {
          const diff = await git(
            fixture.origin,
            'diff-tree',
            '-p',
            '--no-commit-id',
            ref,
          )
          return { data: `${diff}\n` }
        },
      },
    },
  } as unknown as CheckoutProps['github']

  return { github, context, core, failedMessages }
}

test('default checkout creates all four worktrees and mounts tmpfs on Linux', async () => {
  const fixture = await createFixtureRepo()
  try {
    const { github, context, core, failedMessages } = createMocks(fixture)
    const recordedCommands: string[][] = []

    await checkout({
      github,
      context,
      core,
      cwd: fixture.workspace,
      env: {
        ...process.env,
        MERGED_SHA: fixture.mergedSha,
        TARGET_SHA: fixture.targetSha,
        RUNNER_OS: 'Linux',
      },
      runCommand: async (cmd, ...args) => {
        recordedCommands.push([cmd, ...args])
        if (cmd === 'sudo' && args[0] === 'mount') {
          return
        }
        await execFileAsync(cmd, args, { cwd: fixture.workspace })
      },
    })

    assert.deepEqual(failedMessages, [])

    // Verify full ./nixpkgs tmpfs mount on Linux by default
    assert.ok(
      recordedCommands.some(
        (cmd) =>
          cmd[0] === 'sudo' &&
          cmd[1] === 'mount' &&
          cmd[2] === '-t' &&
          cmd[3] === 'tmpfs' &&
          cmd[5] === 'nixpkgs',
      ),
    )

    // Verify all 4 worktrees are real directories with expected contents
    for (const dir of [
      'untrusted',
      'untrusted-pinned',
      'trusted',
      'trusted-pinned',
    ]) {
      const stat = await lstat(join(fixture.workspace, 'nixpkgs', dir))
      assert.equal(stat.isDirectory(), true, `${dir} should be a directory`)
    }
    assert.equal(
      (
        await readFile(
          join(fixture.workspace, 'nixpkgs', 'untrusted', 'hello.txt'),
          'utf-8',
        )
      ).trim(),
      'merged',
    )
    assert.equal(
      (
        await readFile(
          join(fixture.workspace, 'nixpkgs', 'trusted', 'hello.txt'),
          'utf-8',
        )
      ).trim(),
      'target',
    )
    assert.equal(
      (
        await readFile(
          join(fixture.workspace, 'nixpkgs', 'untrusted-pinned', 'README.md'),
          'utf-8',
        )
      ).trim(),
      'pinnedA',
    )
  } finally {
    await rm(fixture.root, { recursive: true, force: true })
  }
})

test('misc-style merged-only checkout on macOS skips tmpfs and trusted worktrees', async () => {
  const fixture = await createFixtureRepo()
  try {
    const { github, context, core, failedMessages } = createMocks(fixture)
    const recordedCommands: string[][] = []

    await checkout({
      github,
      context,
      core,
      cwd: fixture.workspace,
      env: {
        ...process.env,
        MERGED_SHA: fixture.mergedSha,
        RUNNER_OS: 'macOS',
      },
      runCommand: async (cmd, ...args) => {
        recordedCommands.push([cmd, ...args])
        await execFileAsync(cmd, args, { cwd: fixture.workspace })
      },
    })

    assert.deepEqual(failedMessages, [])
    assert.equal(
      recordedCommands.some((cmd) => cmd[0] === 'sudo'),
      false,
      'macOS should not invoke sudo mount',
    )

    assert.equal(
      (
        await lstat(join(fixture.workspace, 'nixpkgs', 'untrusted'))
      ).isDirectory(),
      true,
    )
    assert.equal(
      (
        await lstat(join(fixture.workspace, 'nixpkgs', 'untrusted-pinned'))
      ).isDirectory(),
      true,
    )
    await assert.rejects(() =>
      access(join(fixture.workspace, 'nixpkgs', 'trusted')),
    )
  } finally {
    await rm(fixture.root, { recursive: true, force: true })
  }
})

test('versioned pin-bump applies patch only to untrusted and cleans up patch file', async () => {
  const fixture = await createFixtureRepo()
  try {
    const { github, context, core, failedMessages } = createMocks(fixture)

    await checkout({
      github,
      context,
      core,
      cwd: fixture.workspace,
      env: {
        ...process.env,
        MERGED_SHA: fixture.targetSha,
        TARGET_SHA: fixture.targetSha,
        PIN_BUMP_SHA: fixture.pinBumpSha,
        RUNNER_OS: 'macOS',
      },
    })

    assert.deepEqual(failedMessages, [])

    const untrustedPinnedJson = JSON.parse(
      await readFile(
        join(fixture.workspace, 'nixpkgs', 'untrusted', 'ci', 'pinned.json'),
        'utf-8',
      ),
    )
    const trustedPinnedJson = JSON.parse(
      await readFile(
        join(fixture.workspace, 'nixpkgs', 'trusted', 'ci', 'pinned.json'),
        'utf-8',
      ),
    )

    assert.equal(untrustedPinnedJson.pins.nixpkgs.revision, fixture.pinnedB)
    assert.equal(trustedPinnedJson.pins.nixpkgs.revision, fixture.pinnedA)
    assert.equal(
      (
        await readFile(
          join(fixture.workspace, 'nixpkgs', 'untrusted-pinned', 'README.md'),
          'utf-8',
        )
      ).trim(),
      'pinnedB',
    )
    assert.equal(
      (
        await readFile(
          join(fixture.workspace, 'nixpkgs', 'trusted-pinned', 'README.md'),
          'utf-8',
        )
      ).trim(),
      'pinnedA',
    )

    await assert.rejects(() =>
      access(join(fixture.workspace, 'pin-bump.patch')),
    )
  } finally {
    await rm(fixture.root, { recursive: true, force: true })
  }
})

test('conflicting pin-bump calls core.setFailed and removes pin-bump.patch', async () => {
  const fixture = await createFixtureRepo()
  try {
    const { github, context, core, failedMessages } = createMocks(fixture)

    await checkout({
      github,
      context,
      core,
      cwd: fixture.workspace,
      env: {
        ...process.env,
        MERGED_SHA: fixture.targetSha,
        TARGET_SHA: fixture.targetSha,
        PIN_BUMP_SHA: fixture.conflictingPinBumpSha,
        RUNNER_OS: 'macOS',
      },
    })

    assert.equal(failedMessages.length, 1)
    assert.match(
      failedMessages[0],
      new RegExp(
        `Failed to apply ci/pinned\\.json bump commit ${fixture.conflictingPinBumpSha}\\.`,
      ),
    )
    await assert.rejects(() =>
      access(join(fixture.workspace, 'pin-bump.patch')),
    )
  } finally {
    await rm(fixture.root, { recursive: true, force: true })
  }
})

test('opt-in DEDUPLICATE_PINNED and TMPFS_ACTIVE_ONLY compose cleanly', async () => {
  const fixture = await createFixtureRepo()
  try {
    const { github, context, core, failedMessages } = createMocks(fixture)
    const recordedCommands: string[][] = []

    await checkout({
      github,
      context,
      core,
      cwd: fixture.workspace,
      env: {
        ...process.env,
        MERGED_SHA: fixture.mergedSha,
        TARGET_SHA: fixture.targetSha,
        DEDUPLICATE_PINNED: 'true',
        TMPFS_ACTIVE_ONLY: 'true',
        RUNNER_OS: 'Linux',
      },
      runCommand: async (cmd, ...args) => {
        recordedCommands.push([cmd, ...args])
        if (cmd === 'sudo' && args[0] === 'mount') {
          return
        }
        await execFileAsync(cmd, args, { cwd: fixture.workspace })
      },
    })

    assert.deepEqual(failedMessages, [])

    // Verify tmpfs mounted only on nixpkgs/untrusted
    const mountCmd = recordedCommands.find(
      (cmd) => cmd[0] === 'sudo' && cmd[1] === 'mount',
    )
    assert.ok(mountCmd, 'expected sudo mount to be invoked')
    assert.equal(mountCmd[mountCmd.length - 1], join('nixpkgs', 'untrusted'))

    // Verify untrusted-pinned is a symlink to trusted-pinned
    const linkStat = await lstat(
      join(fixture.workspace, 'nixpkgs', 'untrusted-pinned'),
    )
    assert.equal(linkStat.isSymbolicLink(), true)
    assert.equal(
      await readlink(join(fixture.workspace, 'nixpkgs', 'untrusted-pinned')),
      'trusted-pinned',
    )
  } finally {
    await rm(fixture.root, { recursive: true, force: true })
  }
})

import { spawn } from 'node:child_process'
import { mkdir, rm, symlink, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import type * as actionsCore from '@actions/core'
import type { context as actionsContext } from '@actions/github'
import type { GitHub } from '@actions/github/lib/utils'

export type RunCommand = (cmd: string, ...args: string[]) => Promise<void>

export interface CheckoutProps {
  github: InstanceType<typeof GitHub>
  context: typeof actionsContext
  core: typeof actionsCore
  cwd?: string
  env?: NodeJS.ProcessEnv
  runCommand?: RunCommand
}

function createRunner(cwd: string): RunCommand {
  return async (cmd: string, ...args: string[]): Promise<void> => {
    return new Promise((resolve, reject) => {
      const proc = spawn(cmd, args, {
        cwd,
        stdio: 'inherit',
      })
      proc.on('error', reject)
      proc.on('close', (code) => {
        if (code === 0) resolve()
        else
          reject(new Error(`${cmd} ${args.join(' ')} exited with code ${code}`))
      })
    })
  }
}

export default async function checkout({
  github,
  context,
  core,
  cwd = '.',
  env = process.env,
  runCommand,
}: CheckoutProps): Promise<void> {
  const run = runCommand ?? createRunner(cwd)

  // These are set automatically by the sparse checkout for ci/github-script.
  // Undo them, otherwise git fetch below will not do anything.
  await run('git', 'config', 'unset', 'remote.origin.promisor')
  await run('git', 'config', 'unset', 'remote.origin.partialclonefilter')

  // Getting the pinned SHA via API allows us to do one single fetch call for all commits.
  // Otherwise we would have to fetch merged/target first, read pinned, fetch again.
  // A single fetch call comes with a lot less overhead. The fetch takes essentially the
  // same time no matter whether its 1, 2 or 3 commits at once.
  async function getPinnedSha(
    ref: string | undefined,
  ): Promise<string | undefined> {
    if (!ref) return undefined
    const contentObject = (
      await github.rest.repos.getContent({
        ...context.repo,
        path: 'ci/pinned.json',
        ref,
      })
    ).data
    if (!('type' in contentObject) || contentObject.type !== 'file') {
      throw new Error(`Fetched ci/pinned.json at ${ref} is not a file`)
    }
    const { content, encoding } = contentObject
    const pinned = JSON.parse(
      Buffer.from(content, encoding as BufferEncoding).toString(),
    )
    return pinned.pins.nixpkgs.revision
  }

  // Getting the pin-bump diff via the API avoids issues with `git fetch`
  // thin-packs not having enough base objects to be applied locally.
  // Returns a unified diff suitable for `git apply`.
  async function getPinBumpDiff(ref: string): Promise<string> {
    const { data } = await github.rest.repos.getCommit({
      mediaType: { format: 'diff' },
      ...context.repo,
      ref,
    })
    return data as unknown as string
  }

  const mergedSha = env.MERGED_SHA
  const targetSha = env.TARGET_SHA
  const pinBumpSha = env.PIN_BUMP_SHA
  const deduplicatePinnedEnabled =
    env.DEDUPLICATE_PINNED?.toLowerCase() === 'true'
  const tmpfsActiveOnly = env.TMPFS_ACTIVE_ONLY?.toLowerCase() === 'true'

  const untrustedPinnedSha = await getPinnedSha(pinBumpSha || mergedSha)
  const trustedPinnedSha = await getPinnedSha(targetSha)
  const deduplicatePinned = Boolean(
    deduplicatePinnedEnabled &&
      untrustedPinnedSha &&
      trustedPinnedSha &&
      untrustedPinnedSha === trustedPinnedSha,
  )

  const commits = [
    {
      sha: mergedSha,
      path: 'untrusted',
    },
    ...(!deduplicatePinned
      ? [
          {
            sha: untrustedPinnedSha,
            path: 'untrusted-pinned',
          },
        ]
      : []),
    {
      sha: targetSha,
      path: 'trusted',
    },
    {
      sha: trustedPinnedSha,
      path: 'trusted-pinned',
    },
  ].filter((entry): entry is { sha: string; path: string } =>
    Boolean(entry.sha),
  )

  console.log('Checking out the following commits:', commits)
  if (deduplicatePinned) {
    console.log(
      'Deduplicating identical pinned SHA: symlinking nixpkgs/untrusted-pinned -> trusted-pinned',
    )
  }

  // Fetching all commits at once is much faster than doing multiple checkouts.
  // This would fail without --refetch, because we had a partial clone before, but changed it above.
  const uniqueShas = [...new Set(commits.map(({ sha }) => sha))]
  await run('git', 'fetch', '--depth=1', '--refetch', 'origin', ...uniqueShas)

  // On Linux, checking out onto tmpfs takes 1s and is faster by at least 10x.
  // Currently, on Darwin we can only allocate 3.5GB, which isn't enough.
  // See https://github.com/NixOS/nixpkgs/pull/506437
  // When TMPFS_ACTIVE_ONLY is enabled on Linux, mount tmpfs only at nixpkgs/untrusted
  // to reclaim ~1.0-1.5 GiB of runner RAM while keeping the active eval worktree fast.
  const nixpkgsDir = join(cwd, 'nixpkgs')
  await mkdir(nixpkgsDir)
  if (env.RUNNER_OS === 'Linux') {
    if (tmpfsActiveOnly) {
      if (mergedSha) {
        const untrustedDir = join('nixpkgs', 'untrusted')
        await mkdir(join(cwd, untrustedDir))
        const uid = process.getuid?.() ?? 0
        const gid = process.getgid?.() ?? 0
        await run(
          'sudo',
          'mount',
          '-t',
          'tmpfs',
          '-o',
          `uid=${uid},gid=${gid},mode=0755`,
          'tmpfs',
          untrustedDir,
        )
      }
    } else {
      await run('sudo', 'mount', '-t', 'tmpfs', 'tmpfs', 'nixpkgs')
    }
  }

  // Git worktree setup can race when multiple worktrees are created and
  // initialized at the same time against one repository. See #511286.
  // Keep the setup sequential so shared repo config updates cannot contend.
  for (const { sha, path } of commits) {
    await run(
      'git',
      'worktree',
      'add',
      join('nixpkgs', path),
      sha,
      '--no-checkout',
    )
    await run('git', '-C', join('nixpkgs', path), 'sparse-checkout', 'disable')
    await run('git', '-C', join('nixpkgs', path), 'checkout', '--progress')
  }

  if (deduplicatePinned) {
    await symlink('trusted-pinned', join(nixpkgsDir, 'untrusted-pinned'))
  }

  // Apply pin bump to untrusted worktree
  if (pinBumpSha) {
    const patchPath = join(cwd, 'pin-bump.patch')
    console.log('Fetching ci/pinned.json bump commit:', pinBumpSha)
    await writeFile(patchPath, await getPinBumpDiff(pinBumpSha))

    console.log('Applying untrusted ci/pinned.json bump to ./nixpkgs/untrusted')
    try {
      await run(
        'git',
        '-C',
        join('nixpkgs', 'untrusted'),
        'apply',
        '--3way',
        join('..', '..', 'pin-bump.patch'),
      )
    } catch {
      core.setFailed(
        [
          `Failed to apply ci/pinned.json bump commit ${pinBumpSha}.`,
          `This commit does not apply cleanly onto the untrusted base ${mergedSha}.`,
          'Please rebase the PR or ensure the pin bump is standalone.',
        ].join(' '),
      )
      return
    } finally {
      await rm(patchPath)
    }
  }

  console.log('final disk usage:')
  await run('df', '-h')
}

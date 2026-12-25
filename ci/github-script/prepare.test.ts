import assert from 'node:assert/strict'
import test from 'node:test'
import prepare from './prepare.ts'

type CompareResponse = {
  total_commits: number
  merge_base_commit: { sha: string }
}

type MockOptions = {
  baseRef?: string
  headRef?: string
  baseRepo?: string
  headRepo?: string
  baseSha?: string
  headSha?: string
  mergeable?: boolean
  mergeCommitSha?: string | null
  branches?: string[]
  compareResults?: Record<string, CompareResponse>
  files?: string[]
  systems?: string[]
  dry?: boolean
  failOn?: 'compare' | 'getCommit' | 'getContent' | 'listFiles'
  delayMs?: number
}

function createHarness(opts: MockOptions = {}) {
  const {
    baseRef = 'master',
    headRef = 'fix-foo',
    baseRepo = 'NixOS/nixpkgs',
    headRepo = 'contributor/nixpkgs',
    baseSha = 'base-sha-000',
    headSha = 'head-sha-111',
    mergeable = true,
    mergeCommitSha = 'merge-sha-222',
    branches = [
      'master',
      'staging',
      'staging-next',
      'staging-nixos',
      'haskell-updates',
      'release-26.05',
      'staging-26.05',
      'staging-next-26.05',
      'staging-nixos-26.05',
      'release-25.11',
      'staging-25.11',
      'staging-next-25.11',
      'staging-nixos-25.11',
    ],
    compareResults = {},
    files = ['pkgs/by-name/he/hello/package.nix'],
    systems = ['x86_64-linux', 'aarch64-linux'],
    dry = false,
    failOn,
    delayMs = 0,
  } = opts

  const sleep = () =>
    delayMs > 0
      ? new Promise((resolve) => setTimeout(resolve, delayMs))
      : Promise.resolve()

  const compareCalls: string[] = []
  const createdReviews: Array<{ event?: string; body?: string }> = []
  const outputs: Record<string, unknown> = {}
  const infos: string[] = []
  const warnings: string[] = []
  let listBranchesCalls = 0
  let listReviewsCalls = 0
  let getCommitCalls = 0
  let getContentCalls = 0
  let listFilesCalls = 0
  let inFlight = 0
  let maxConcurrent = 0

  async function track<T>(fn: () => Promise<T>): Promise<T> {
    inFlight++
    if (inFlight > maxConcurrent) maxConcurrent = inFlight
    try {
      await sleep()
      return await fn()
    } finally {
      inFlight--
    }
  }

  const listBranches = async () =>
    track(async () => {
      listBranchesCalls++
      return branches.map((name) => ({ name }))
    })

  const listFiles = async () =>
    track(async () => {
      listFilesCalls++
      if (failOn === 'listFiles') throw new Error('listFiles failed')
      return files.map((filename) => ({ filename }))
    })

  const listReviews = async () =>
    track(async () => {
      listReviewsCalls++
      return []
    })

  const github = {
    paginate: async (fn: (...args: unknown[]) => Promise<unknown>) => fn(),
    graphql: async () => ({}),
    rest: {
      pulls: {
        get: async () =>
          track(async () => ({
            data: {
              state: 'open',
              mergeable,
              merge_commit_sha: mergeCommitSha,
              base: {
                ref: baseRef,
                sha: baseSha,
                repo: { full_name: baseRepo },
              },
              head: {
                ref: headRef,
                sha: headSha,
                repo: { full_name: headRepo },
              },
            },
          })),
        listFiles,
        listReviews,
        createReview: async (params: { event?: string; body?: string }) =>
          track(async () => {
            createdReviews.push({ event: params.event, body: params.body })
            return { data: {} }
          }),
        updateReview: async () => ({ data: {} }),
        dismissReview: async () => ({ data: {} }),
      },
      repos: {
        listBranches,
        compareCommitsWithBasehead: async ({
          basehead,
        }: {
          basehead: string
        }) =>
          track(async () => {
            compareCalls.push(basehead)
            if (failOn === 'compare') throw new Error('compare failed')
            const basePart = basehead.split('...')[0]
            const hit = compareResults[basehead] ?? compareResults[basePart]
            if (!hit) {
              throw new Error(`Unexpected compare basehead: ${basehead}`)
            }
            return { data: hit }
          }),
        getCommit: async () =>
          track(async () => {
            getCommitCalls++
            if (failOn === 'getCommit') throw new Error('getCommit failed')
            return {
              data: {
                parents: [{ sha: 'target-parent-sha' }, { sha: headSha }],
              },
            }
          }),
        getContent: async () =>
          track(async () => {
            getContentCalls++
            if (failOn === 'getContent') throw new Error('getContent failed')
            return {
              data: {
                type: 'file',
                encoding: 'base64',
                content: Buffer.from(JSON.stringify(systems)).toString(
                  'base64',
                ),
              },
            }
          }),
      },
    },
  }

  const context = {
    repo: { owner: 'NixOS', repo: 'nixpkgs' },
    payload: { pull_request: { number: 12345 } },
  }

  const core = {
    info: (msg: string) => infos.push(msg),
    warning: (msg: string) => warnings.push(msg),
    setOutput: (name: string, value: unknown) => {
      outputs[name] = value
    },
  }

  return {
    run: () =>
      prepare({
        github: github as unknown as Parameters<typeof prepare>[0]['github'],
        context: context as unknown as Parameters<typeof prepare>[0]['context'],
        core: core as unknown as Parameters<typeof prepare>[0]['core'],
        dry,
      }),
    compareCalls,
    createdReviews,
    outputs,
    infos,
    warnings,
    get counts() {
      return {
        listBranchesCalls,
        listReviewsCalls,
        getCommitCalls,
        getContentCalls,
        listFilesCalls,
        maxConcurrent,
      }
    },
  }
}

const distantBranch = {
  total_commits: 10000,
  merge_base_commit: { sha: 'distant' },
}

for (const [baseRef, expected] of [
  ['release-26.11', 'master'],
  ['master', 'release-26.11'],
]) {
  test(`near a branch cut, request changes when ${expected} is closer than ${baseRef}`, async () => {
    const h = createHarness({
      baseRef,
      branches: ['master', 'release-26.05', 'release-26.11'],
      compareResults: {
        [baseRef]: { total_commits: 24, merge_base_commit: { sha: baseRef } },
        [expected]: { total_commits: 1, merge_base_commit: { sha: expected } },
      },
    })

    await h.run()

    assert.deepEqual(h.compareCalls.sort(), [
      'master...head-sha-111',
      'release-26.11...head-sha-111',
    ])
    assert.ok(h.infos.includes(`best candidate: ${expected}`))
    assert.equal(h.createdReviews.length, 1)
    assert.equal(h.createdReviews[0].event, 'REQUEST_CHANGES')
    assert.match(h.createdReviews[0].body ?? '', /but 23 commits/)
  })
}

test('tied primaries use master for staging comparisons and prefer the current target', async () => {
  const h = createHarness({
    baseRef: 'release-26.11',
    branches: ['release-26.11', 'master', 'staging', 'staging-26.11'],
    compareResults: {
      master: { total_commits: 2, merge_base_commit: { sha: 'master' } },
      'release-26.11': {
        total_commits: 2,
        merge_base_commit: { sha: 'release' },
      },
      staging: { total_commits: 2, merge_base_commit: { sha: 'staging' } },
    },
  })

  await h.run()

  assert.ok(h.infos.includes('This PR is for NixOS unstable.'))
  assert.ok(h.infos.includes('candidates: release-26.11,master,staging'))
  assert.equal(h.createdReviews.length, 0)
})

test('master PR checks only the newest release, deduplicates master, and overlaps API calls', async () => {
  const h = createHarness({
    baseRef: 'master',
    delayMs: 15,
    compareResults: {
      'release-26.05': distantBranch,
      master: { total_commits: 1, merge_base_commit: { sha: 'mb-master' } },
      staging: { total_commits: 40, merge_base_commit: { sha: 'mb-staging' } },
      'staging-next': {
        total_commits: 20,
        merge_base_commit: { sha: 'mb-staging-next' },
      },
      'staging-nixos': {
        total_commits: 30,
        merge_base_commit: { sha: 'mb-staging-nixos' },
      },
      'haskell-updates': {
        total_commits: 50,
        merge_base_commit: { sha: 'mb-haskell' },
      },
    },
  })

  await h.run()

  assert.deepEqual(
    h.compareCalls.filter((c) => c.startsWith('release-')),
    ['release-26.05...head-sha-111'],
  )
  // master must be queried exactly once (never duplicated via base.ref).
  assert.equal(
    h.compareCalls.filter((c) => c.startsWith('master...')).length,
    1,
  )
  assert.equal(h.compareCalls.length, 6)
  assert.ok(h.infos.includes('candidates: master'))
  assert.ok(h.infos.includes('best candidate: master'))
  assert.equal(h.createdReviews.length, 0)
  assert.equal(h.counts.listReviewsCalls, 1) // dismissReviews ran
  assert.ok(h.counts.maxConcurrent >= 4)
  assert.equal(h.outputs.mergedSha, 'merge-sha-222')
  assert.equal(h.outputs.targetSha, 'target-parent-sha')
  assert.deepEqual(h.outputs.systems, ['x86_64-linux', 'aarch64-linux'])
  assert.deepEqual(h.outputs.touched, [])
})

test('staging PR deduplicates staging and breaks ties in favor of base.ref', async () => {
  const h = createHarness({
    baseRef: 'staging-next',
    compareResults: {
      'release-26.05': distantBranch,
      master: { total_commits: 2, merge_base_commit: { sha: 'mb-master' } },
      staging: { total_commits: 2, merge_base_commit: { sha: 'mb-staging' } },
      'staging-next': {
        total_commits: 2,
        merge_base_commit: { sha: 'mb-staging-next' },
      },
      'staging-nixos': {
        total_commits: 10,
        merge_base_commit: { sha: 'mb-staging-nixos' },
      },
      'haskell-updates': {
        total_commits: 15,
        merge_base_commit: { sha: 'mb-haskell' },
      },
    },
  })

  await h.run()

  assert.equal(
    h.compareCalls.filter((c) => c.startsWith('staging-next...')).length,
    1,
  )
  assert.equal(h.compareCalls.length, 6)
  assert.ok(h.infos.includes('candidates: staging-next,master,staging'))
  assert.ok(h.infos.includes('best candidate: staging-next'))
  assert.equal(h.createdReviews.length, 0)
})

test('release-25.11 backport reuses the target comparison after two capped primaries', async () => {
  const h = createHarness({
    baseRef: 'release-25.11',
    compareResults: {
      master: distantBranch,
      'release-26.05': distantBranch,
      'release-25.11': {
        total_commits: 1,
        merge_base_commit: { sha: 'mb-2511' },
      },
      'staging-25.11': {
        total_commits: 25,
        merge_base_commit: { sha: 'mb-s2511' },
      },
      'staging-next-25.11': {
        total_commits: 12,
        merge_base_commit: { sha: 'mb-sn2511' },
      },
      'staging-nixos-25.11': {
        total_commits: 18,
        merge_base_commit: { sha: 'mb-snx2511' },
      },
    },
  })

  await h.run()

  assert.deepEqual(
    h.compareCalls.filter(
      (c) => c.startsWith('master...') || c.startsWith('release-26.05...'),
    ),
    ['master...head-sha-111', 'release-26.05...head-sha-111'],
  )
  assert.equal(
    h.compareCalls.filter((c) => c.startsWith('release-25.11...')).length,
    1,
  )
  assert.equal(h.compareCalls.length, 6)
  assert.ok(h.infos.includes('This PR is for NixOS 25.11.'))
  assert.ok(h.infos.includes('best candidate: release-25.11'))
  assert.equal(h.createdReviews.length, 0)
})

test('staging-26.05 PR checks master and deduplicates staging-26.05', async () => {
  const h = createHarness({
    baseRef: 'staging-26.05',
    compareResults: {
      master: distantBranch,
      'release-26.05': {
        total_commits: 80,
        merge_base_commit: { sha: 'mb-2605' },
      },
      'staging-26.05': {
        total_commits: 1,
        merge_base_commit: { sha: 'mb-s2605' },
      },
      'staging-next-26.05': {
        total_commits: 40,
        merge_base_commit: { sha: 'mb-sn2605' },
      },
      'staging-nixos-26.05': {
        total_commits: 60,
        merge_base_commit: { sha: 'mb-snx2605' },
      },
    },
  })

  await h.run()

  assert.deepEqual(
    h.compareCalls.filter((c) => c.startsWith('master...')),
    ['master...head-sha-111'],
  )
  assert.equal(
    h.compareCalls.filter((c) => c.startsWith('staging-26.05...')).length,
    1,
  )
  assert.ok(h.infos.includes('This PR is for NixOS 26.05.'))
  assert.ok(h.infos.includes('best candidate: staging-26.05'))
  assert.equal(h.createdReviews.length, 0)
})

test('wrong base branch (staging PR targeting master) posts review without re-querying base.ref', async () => {
  const h = createHarness({
    baseRef: 'master',
    compareResults: {
      'release-26.05': distantBranch,
      master: { total_commits: 400, merge_base_commit: { sha: 'mb-master' } },
      staging: { total_commits: 1, merge_base_commit: { sha: 'mb-staging' } },
      'staging-next': {
        total_commits: 200,
        merge_base_commit: { sha: 'mb-sn' },
      },
      'staging-nixos': {
        total_commits: 300,
        merge_base_commit: { sha: 'mb-snx' },
      },
      'haskell-updates': {
        total_commits: 500,
        merge_base_commit: { sha: 'mb-hu' },
      },
    },
  })

  await h.run()

  assert.equal(
    h.compareCalls.filter((c) => c.startsWith('master...')).length,
    1,
  )
  assert.equal(h.createdReviews.length, 1)
  assert.equal(h.createdReviews[0].event, 'REQUEST_CHANGES')
  assert.match(
    h.createdReviews[0].body ?? '',
    /base branch is set to `master`, but 399 commits from the `staging` branch are included/,
  )
  assert.match(
    h.createdReviews[0].body ?? '',
    /git rebase --onto mb-master mb-staging/,
  )
})

test('wrong release branch (release-25.11 PR targeting master) falls back across releases and posts review', async () => {
  const h = createHarness({
    baseRef: 'master',
    compareResults: {
      master: { total_commits: 10000, merge_base_commit: { sha: 'mb-master' } },
      'release-26.05': {
        total_commits: 10000,
        merge_base_commit: { sha: 'mb-2605' },
      },
      'release-25.11': {
        total_commits: 2,
        merge_base_commit: { sha: 'mb-2511' },
      },
      'staging-25.11': {
        total_commits: 50,
        merge_base_commit: { sha: 'mb-s2511' },
      },
      'staging-next-25.11': {
        total_commits: 20,
        merge_base_commit: { sha: 'mb-sn2511' },
      },
      'staging-nixos-25.11': {
        total_commits: 30,
        merge_base_commit: { sha: 'mb-snx2511' },
      },
    },
  })

  await h.run()

  assert.equal(
    h.compareCalls.filter((c) => c.startsWith('master...')).length,
    1,
  )
  assert.ok(h.infos.includes('This PR is for NixOS 25.11.'))
  assert.ok(h.infos.includes('best candidate: release-25.11'))
  assert.equal(h.createdReviews.length, 1)
  assert.match(
    h.createdReviews[0].body ?? '',
    /base branch is set to `master`, but at least 10000 commits from the `release-25.11` branch are included/,
  )
})

test('wrong release branch (master PR targeting release-25.11) falls back to master', async () => {
  const h = createHarness({
    baseRef: 'release-25.11',
    compareResults: {
      'release-26.05': distantBranch,
      'release-25.11': {
        total_commits: 10000,
        merge_base_commit: { sha: 'mb-2511' },
      },
      master: { total_commits: 1, merge_base_commit: { sha: 'mb-master' } },
      staging: { total_commits: 30, merge_base_commit: { sha: 'mb-staging' } },
      'staging-next': {
        total_commits: 20,
        merge_base_commit: { sha: 'mb-sn' },
      },
      'staging-nixos': {
        total_commits: 25,
        merge_base_commit: { sha: 'mb-snx' },
      },
      'haskell-updates': {
        total_commits: 40,
        merge_base_commit: { sha: 'mb-hu' },
      },
    },
  })

  await h.run()

  assert.deepEqual(
    h.compareCalls.filter((c) => c.startsWith('release-26.05...')),
    ['release-26.05...head-sha-111'],
  )
  assert.ok(h.infos.includes('This PR is for NixOS unstable.'))
  assert.ok(h.infos.includes('best candidate: master'))
  assert.equal(h.createdReviews.length, 1)
  assert.match(
    h.createdReviews[0].body ?? '',
    /base branch is set to `release-25.11`, but at least 10000 commits from the `master` branch are included/,
  )
})

test('custom versioned WIP base branch does not query nonexistent release branch', async () => {
  const h = createHarness({
    baseRef: 'my-feature-99.99',
    compareResults: {
      'release-26.05': distantBranch,
      'my-feature-99.99': {
        total_commits: 1,
        merge_base_commit: { sha: 'mb-wip' },
      },
      master: { total_commits: 50, merge_base_commit: { sha: 'mb-master' } },
      staging: { total_commits: 60, merge_base_commit: { sha: 'mb-staging' } },
      'staging-next': {
        total_commits: 55,
        merge_base_commit: { sha: 'mb-sn' },
      },
      'staging-nixos': {
        total_commits: 58,
        merge_base_commit: { sha: 'mb-snx' },
      },
      'haskell-updates': {
        total_commits: 70,
        merge_base_commit: { sha: 'mb-hu' },
      },
    },
  })

  await h.run()

  assert.deepEqual(
    h.compareCalls.filter((c) => c.startsWith('release-99.99...')),
    [],
  )
  assert.ok(h.infos.includes('best candidate: my-feature-99.99'))
  assert.equal(h.createdReviews.length, 0)
})

test('merge conflict PR uses merge_base_commit and detects ci/pinned.json', async () => {
  const h = createHarness({
    baseRef: 'master',
    headRef: 'staging',
    baseRepo: 'NixOS/nixpkgs',
    headRepo: 'NixOS/nixpkgs',
    mergeable: false,
    mergeCommitSha: null,
    files: ['ci/pinned.json', 'pkgs/by-name/he/hello/package.nix'],
    compareResults: {
      'base-sha-000...head-sha-111': {
        total_commits: 3,
        merge_base_commit: { sha: 'conflict-target-sha' },
      },
    },
  })

  await h.run()

  // Development merge skips WIP branch check.
  assert.equal(h.counts.listBranchesCalls, 0)
  assert.equal(h.counts.getCommitCalls, 0)
  assert.ok(h.warnings.includes('The PR has a merge conflict.'))
  assert.equal(h.outputs.mergedSha, 'head-sha-111')
  assert.equal(h.outputs.targetSha, 'conflict-target-sha')
  assert.deepEqual(h.outputs.touched, ['pinned'])
})

test('channel target branch posts review and throws early', async () => {
  const h = createHarness({
    baseRef: 'nixos-26.05',
  })

  await assert.rejects(() => h.run(), /The PR targets a channel branch\./)
  assert.equal(h.createdReviews.length, 1)
  assert.equal(h.counts.listBranchesCalls, 0)
  assert.equal(h.counts.getCommitCalls, 0)
  assert.equal(h.counts.listFilesCalls, 0)
})

for (const failOn of [
  'compare',
  'getCommit',
  'getContent',
  'listFiles',
] as const) {
  test(`propagates ${failOn} errors without setting downstream outputs`, async () => {
    const h = createHarness({
      baseRef: 'master',
      failOn,
      branches: ['master', 'staging'],
      compareResults: {
        master: { total_commits: 80, merge_base_commit: { sha: 'mb-master' } },
        staging: { total_commits: 1, merge_base_commit: { sha: 'mb-staging' } },
      },
    })

    await assert.rejects(h.run(), new RegExp(`${failOn} failed`))
    // The mock calls resolve in microtasks. Give pending comparisons a turn
    // to finish so a review posted after rejection also fails the test.
    await new Promise((resolve) => setImmediate(resolve))
    assert.equal(h.createdReviews.length, 0)
    assert.equal(h.counts.listReviewsCalls, 0)
    assert.equal(h.outputs.mergedSha, undefined)
    assert.equal(h.outputs.targetSha, undefined)
    assert.equal(h.outputs.systems, undefined)
    assert.equal(h.outputs.touched, undefined)
  })
}

test('a failed file listing also prevents dismissal on a correct target', async () => {
  const h = createHarness({
    branches: ['master'],
    failOn: 'listFiles',
    compareResults: {
      master: { total_commits: 1, merge_base_commit: { sha: 'mb-master' } },
    },
  })

  await assert.rejects(h.run(), /listFiles failed/)
  await new Promise((resolve) => setImmediate(resolve))
  assert.equal(h.counts.listReviewsCalls, 0)
})

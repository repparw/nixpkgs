import assert from 'node:assert/strict'
import test from 'node:test'
import prepare from './prepare.ts'

async function checkTarget(base: string, distances: Record<string, number>) {
  const calls: string[] = []
  const log: string[] = []
  const github = {
    paginate: async (list: () => unknown[]) => list(),
    rest: {
      pulls: {
        get: async () => ({
          data: {
            state: 'open',
            mergeable: true,
            merge_commit_sha: 'merge',
            base: { ref: base, repo: { full_name: 'NixOS/nixpkgs' } },
            head: { sha: 'head', repo: { full_name: 'fork/nixpkgs' } },
          },
        }),
        listFiles: () => [],
        listReviews: () => [],
      },
      repos: {
        listBranches: () => Object.keys(distances).map((name) => ({ name })),
        compareCommitsWithBasehead: async ({
          basehead,
        }: {
          basehead: string
        }) => {
          const [branch] = basehead.split('...')
          calls.push(branch)
          assert.ok(Object.hasOwn(distances, branch))
          return {
            data: {
              total_commits: distances[branch],
              merge_base_commit: { sha: `base-of-${branch}` },
            },
          }
        },
        getCommit: async () => ({ data: { parents: [{ sha: 'target' }] } }),
        getContent: async () => ({
          data: { type: 'file', encoding: 'utf8', content: '[]' },
        }),
      },
    },
  }

  await prepare({
    github,
    context: { repo: {}, payload: { pull_request: { number: 1 } } },
    core: { info: (message: string) => log.push(message), setOutput() {} },
    dry: true,
  } as unknown as Parameters<typeof prepare>[0])

  assert.deepEqual(calls, [...new Set(calls)])
  return { calls, log }
}

test('a primary target is compared and listed once', async () => {
  const { calls, log } = await checkTarget('master', {
    master: 1,
    'release-26.05': 10000,
    'release-26.11': 24,
    staging: 2,
  })
  assert.deepEqual(calls, ['master', 'release-26.11', 'staging'])
  assert.ok(log.includes('candidates: master'))
})

test('a secondary target wins a tie without another comparison', async () => {
  const { log } = await checkTarget('staging-next', {
    master: 2,
    staging: 2,
    'staging-next': 2,
  })
  assert.ok(log.includes('candidates: staging-next,master,staging'))
})

test('a backport still checks older releases after capped comparisons', async () => {
  const { calls, log } = await checkTarget('release-26.05', {
    master: 10000,
    'release-26.11': 10000,
    'release-26.05': 1,
    'staging-26.05': 5,
  })
  assert.deepEqual(calls, [
    'master',
    'release-26.11',
    'release-26.05',
    'staging-26.05',
  ])
  assert.ok(log.includes('best candidate: release-26.05'))
})

test('a custom target is checked even when absent from the candidate list', async () => {
  const { calls, log } = await checkTarget('topic', { master: 4, topic: 1 })
  assert.deepEqual(calls, ['master', 'topic'])
  assert.ok(log.includes('best candidate: topic'))
})

for (const [target, expected] of [
  ['master', 'release-26.11'],
  ['release-26.11', 'master'],
]) {
  test(`reuse the comparison of ${target} when recommending ${expected}`, async () => {
    const { log } = await checkTarget(target, { [target]: 24, [expected]: 1 })
    assert.ok(log.includes(`best candidate: ${expected}`))
    assert.ok(
      log.some((line) =>
        line.includes(
          `git rebase --onto base-of-${target} base-of-${expected}`,
        ),
      ),
    )
  })
}

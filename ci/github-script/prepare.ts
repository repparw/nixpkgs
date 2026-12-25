import { dismissReviews, postReview } from './reviews.ts'
import { type BranchClassification, classify } from './supportedBranches.ts'
import supportedSystems from './supportedSystems.ts'

const reviewKey = 'prepare'

type GitHub = InstanceType<typeof import('@actions/github/lib/utils').GitHub>
type Context = typeof import('@actions/github').context
type Core = typeof import('@actions/core')

export default async ({
  github,
  context,
  core,
  dry,
}: {
  github: GitHub
  context: Context
  core: Core
  dry: boolean
}) => {
  const pull_number = context.payload.pull_request?.number
  if (!pull_number) throw new Error('Not a pull request')

  for (const retryInterval of [5, 10, 20, 40, 80]) {
    core.info('Checking whether the pull request can be merged...')
    const prInfo = (
      await github.rest.pulls.get({
        ...context.repo,
        pull_number,
      })
    ).data

    if (prInfo.state !== 'open') throw new Error('PR is not open anymore.')

    if (prInfo.mergeable == null) {
      core.info(
        `GitHub is still computing whether this PR can be merged, waiting ${retryInterval} seconds before trying again...`,
      )
      await new Promise((resolve) => setTimeout(resolve, retryInterval * 1000))
      continue
    }

    const { base, head } = prInfo

    const baseClassification = classify(base.ref)
    core.setOutput('base', baseClassification)
    console.log('base classification:', baseClassification)

    const headClassification =
      base.repo.full_name === head.repo.full_name
        ? classify(head.ref)
        : // PRs from forks are always considered WIP.
          { type: ['wip'] }
    core.setOutput('head', headClassification)
    console.log('head classification:', headClassification)

    if (baseClassification.type.includes('channel')) {
      const { stable, version } = baseClassification
      const body = [
        'The `nixos-*` and `nixpkgs-*` branches are pushed to by the channel release script and should not be merged into directly.',
        '',
        `Make sure you know the [right base branch for your changes](https://github.com/NixOS/nixpkgs/blob/master/CONTRIBUTING.md#branch-conventions), then target the correct branch (probably \`release-${stable ? version : '*'}\` or \`master\`) instead.`,
      ].join('\n')

      await postReview({ github, context, core, dry, body, reviewKey })

      throw new Error('The PR targets a channel branch.')
    }

    const checkBaseBranch = async () => {
      if (!headClassification.type.includes('wip')) return

      // In the following, we look at the git history to determine the base branch that
      // this Pull Request branched off of. This is *supposed* to be the branch that it
      // merges into, but humans make mistakes. Once that happens we want to error out as
      // early as possible.

      // To determine the "real base", we are looking at the merge-base of primary development
      // branches and the head of the PR. The merge-base which results in the least number of
      // commits between that base and head is the real base. We can query for this via GitHub's
      // REST API. There can be multiple candidates for the real base with the same number of
      // commits. In this case we pick the "best" candidate by a fixed ordering of branches,
      // as defined in ci/github-script/supportedBranches.ts.
      //
      // These requests take a while, when comparing against the wrong release - they need
      // to look at way more than 10k commits in that case. Thus, we try to minimize the
      // number of requests across releases:
      // - First, we look at the primary development branches only: master and release-xx.yy,
      //   starting with the primary branch matching the PR's base version when available.
      //   The branch with the fewest commits gives us the release this PR belongs to.
      // - We then compare this number against the relevant staging branches for this release
      //   in parallel to find the exact branch that this belongs to.

      type MergeBaseResult = {
        branch: string
        order: number
        version: BranchClassification['version']
        commits: number
        sha: string
      }

      // Memoize comparisons by branch name so no branch (e.g. `base.ref`) is queried twice.
      const mergeBaseCache = new Map<string, Promise<MergeBaseResult>>()

      function mergeBase({
        branch,
        order,
        version,
      }: Pick<BranchClassification, 'branch' | 'order' | 'version'>) {
        const cached = mergeBaseCache.get(branch)
        if (cached) return cached

        const promise = github.rest.repos
          .compareCommitsWithBasehead({
            ...context.repo,
            basehead: `${branch}...${head.sha}`,
            // Pagination for this endpoint is about the commits listed, which we don't care about.
            per_page: 1,
            // Taking the second page skips the list of files of this changeset.
            page: 2,
          })
          .then(({ data }) => ({
            branch,
            order,
            version,
            commits: data.total_commits,
            sha: data.merge_base_commit.sha,
          }))

        mergeBaseCache.set(branch, promise)
        return promise
      }

      // All potential development branches.
      // Overlap `listBranches` with comparisons against branches guaranteed to exist:
      // `base.ref` is always evaluated, and `master` is checked first for non-stable bases.
      const branchesPromise = github
        .paginate(github.rest.repos.listBranches, {
          ...context.repo,
          per_page: 100,
        })
        .then((list) => list.map(({ name }) => classify(name)))

      const prefetched: Promise<unknown>[] = [mergeBase(baseClassification)]
      if (!baseClassification.stable && base.ref !== 'master') {
        prefetched.push(mergeBase(classify('master')))
      }

      const [branches] = await Promise.all([branchesPromise, ...prefetched])

      // All stable primary development branches from latest to oldest.
      const releases = branches
        .filter(({ stable, type }) => type.includes('primary') && stable)
        .sort((a, b) => b.version.localeCompare(a.version))

      const master = classify('master')
      const canonicalPrimaries = [master, ...releases]

      // Check the primary branch matching the PR's base version first (when it exists)
      // so PRs targeting `master` or `release-*` don't pay a >10k-commit comparison against
      // an unrelated release branch.
      const preferredPrimary = baseClassification.stable
        ? releases.find(({ version }) => version === baseClassification.version)
        : master
      const orderedPrimaries = preferredPrimary
        ? [
            preferredPrimary,
            ...canonicalPrimaries.filter(
              ({ branch }) => branch !== preferredPrimary.branch,
            ),
          ]
        : canonicalPrimaries

      const primaryResults: MergeBaseResult[] = []
      const seenBranches = new Set<string>()

      for (const primary of orderedPrimaries) {
        const nextCandidate = await mergeBase(primary)
        primaryResults.push(nextCandidate)
        seenBranches.add(primary.branch)
        // The number 10000 is principally arbitrary, but the GitHub API returns this value
        // when the number of commits exceeds it in reality. The difference between two stable releases
        // is certainly more than 10k commits, thus this works for us as well: If we're targeting
        // a wrong release, the number *will* be 10000.
        if (nextCandidate.commits < 10000) break
      }

      // Preserve canonical primary ordering ([master, ...releases]) when breaking ties
      // (for example, if every primary branch returned 10000 commits).
      const canonicalOrder = new Map(
        canonicalPrimaries.map((primary, index) => [primary.branch, index]),
      )
      primaryResults.sort(
        (a, b) =>
          (canonicalOrder.get(a.branch) ?? Infinity) -
          (canonicalOrder.get(b.branch) ?? Infinity),
      )

      // Multiple branches can be OK at the same time, if the PR was created of a merge-base,
      // thus storing as array.
      let candidates: MergeBaseResult[] = []
      for (const nextCandidate of primaryResults) {
        if (
          candidates.length === 0 ||
          candidates[0].commits > nextCandidate.commits
        ) {
          candidates = [nextCandidate]
        } else if (candidates[0].commits === nextCandidate.commits) {
          candidates.push(nextCandidate)
        }
      }

      core.info(`This PR is for NixOS ${candidates[0].version}.`)

      // Secondary development branches for the selected version only, plus the current target
      // (even if it's a WIP branch), deduplicated against branches already evaluated.
      const secondary = [
        ...branches.filter(
          ({ type, version }) =>
            type.includes('secondary') && version === candidates[0].version,
        ),
        baseClassification,
      ].filter(({ branch }) => {
        if (seenBranches.has(branch)) return false
        seenBranches.add(branch)
        return true
      })

      const secondaryResults = await Promise.all(secondary.map(mergeBase))
      for (const nextCandidate of secondaryResults) {
        if (candidates[0].commits === nextCandidate.commits)
          candidates.push(nextCandidate)
        if (candidates[0].commits > nextCandidate.commits)
          candidates = [nextCandidate]
      }

      // If the current branch is among the candidates, this is always better than any other,
      // thus sorting at -1.
      candidates = candidates
        .map((candidate) =>
          candidate.branch === base.ref
            ? { ...candidate, order: -1 }
            : candidate,
        )
        .sort((a, b) => a.order - b.order)

      const best = candidates[0]

      core.info('The base branches for this PR are:')
      core.info(`github: ${base.ref}`)
      core.info(
        `candidates: ${candidates.map(({ branch }) => branch).join(',')}`,
      )
      core.info(`best candidate: ${best.branch}`)

      if (best.branch !== base.ref) {
        const current = await mergeBase(baseClassification)
        const body = [
          `The PR's base branch is set to \`${current.branch}\`, but ${current.commits === 10000 ? 'at least 10000' : current.commits - best.commits} commits from the \`${best.branch}\` branch are included. Make sure you know the [right base branch for your changes](https://github.com/NixOS/nixpkgs/blob/master/CONTRIBUTING.md#branch-conventions), then:`,
          `- If the changes should go to the \`${best.branch}\` branch, [change the base branch](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/proposing-changes-to-your-work-with-pull-requests/changing-the-base-branch-of-a-pull-request).`,
          `- If the changes should go to the \`${current.branch}\` branch, rebase your PR onto the correct merge-base:`,
          '  ```bash',
          `  # git rebase --onto $(git merge-base upstream/${current.branch} HEAD) $(git merge-base upstream/${best.branch} HEAD)`,
          `  git rebase --onto ${current.sha} ${best.sha}`,
          `  git push --force-with-lease`,
          '  ```',
        ].join('\n')

        await postReview({
          github,
          context,
          core,
          dry,
          body,
          event: 'REQUEST_CHANGES',
          reviewKey,
        })
      } else {
        await dismissReviews({ github, context, core, dry, reviewKey })
      }
    }

    const getTargetAndSystems = async () => {
      let mergedSha: string
      let targetSha: string
      let isMergeable: boolean

      if (prInfo.mergeable && prInfo.merge_commit_sha != null) {
        isMergeable = true
        mergedSha = prInfo.merge_commit_sha
        targetSha = (
          await github.rest.repos.getCommit({
            ...context.repo,
            ref: prInfo.merge_commit_sha,
          })
        ).data.parents[0].sha
      } else {
        isMergeable = false
        mergedSha = head.sha
        targetSha = (
          await github.rest.repos.compareCommitsWithBasehead({
            ...context.repo,
            basehead: `${base.sha}...${head.sha}`,
          })
        ).data.merge_base_commit.sha
      }

      const systems = await supportedSystems({ github, context, targetSha })
      return { isMergeable, mergedSha, targetSha, systems }
    }

    const getFiles = async () =>
      (
        await github.paginate(github.rest.pulls.listFiles, {
          ...context.repo,
          pull_number,
          per_page: 100,
        })
      ).map((file) => file.filename)

    const [, { isMergeable, mergedSha, targetSha, systems }, files] =
      await Promise.all([checkBaseBranch(), getTargetAndSystems(), getFiles()])

    if (isMergeable) {
      core.info('The PR can be merged.')
    } else {
      core.warning('The PR has a merge conflict.')
    }

    core.info(
      `Checking the commits:\nmerged: ${mergedSha}\ntarget: ${targetSha}`,
    )
    core.setOutput('mergedSha', mergedSha)
    core.setOutput('targetSha', targetSha)
    core.setOutput('systems', systems)

    const touched = []
    if (files.includes('ci/pinned.json')) touched.push('pinned')
    core.setOutput('touched', touched)

    return
  }
  throw new Error(
    "Not retrying anymore. It's likely that GitHub is having internal issues: check https://www.githubstatus.com.",
  )
}

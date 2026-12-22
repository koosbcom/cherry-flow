# Dispatcher provider recovery

Install this kit when provisioning or upgrading the standalone dispatcher with provider routing enabled. The macOS app and the dispatcher are installed separately. Run these commands from the Cherry Flow checkout after provisioning the dispatcher files and before starting the job on a new installation.

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
node kits/dispatcher-recovery/install.mjs check "$dispatcher"
node kits/dispatcher-recovery/install.mjs apply "$dispatcher"
node --test kits/dispatcher-recovery/*.test.mjs
```

The installer checks the dispatcher source for compatible anchors before making changes and saves the originals in the backup directory it prints. It can be run again after provisioning or upgrading the dispatcher. A running dispatcher reloads changed modules after its current tick. Add `--repo owner/name` to both commands to limit fresh-session recovery and reserve reviewer selection to one repo during a staged rollout. This stores the scope in `fallback.recoveryRepos`.

Configure the dispatcher's base `fallback.verifier` with a reserve provider that can review if both the primary and backup builders have touched the branch. The card's reviewer order remains first. A reserve reviewer is skipped if it authored the card or has a known quota limit. If nobody independent is configured, the dispatcher waits for the existing builder's reset. A stale T3 quota record from the previous provider cannot mark the replacement provider depleted.

For an ordinary build, a repeated generic T3 error can start one fresh thread using the same provider, model, and existing worktree. The replacement gets the original card instructions, existing PR, recorded decisions, and open review findings. An answer from you allows one more fresh thread, so a card whose replacement thread also died can still go on. Deployment and promotion cards keep their existing recovery behavior. If there is an unresolved builder error in Needs You, reply to the card once after installation to let the dispatcher resume and recover it.

An incomplete or conflicting verifier report gets one request for a corrected verdict in its existing thread, while the PR head is unchanged. The dispatcher still requires a single valid verdict before advancing the review.

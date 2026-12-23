# Feature branch auto-merge

This kit extends the dispatcher after the step-14 risk kit is installed. The project’s Rules… sheet controls the rule. It starts off and the dispatcher reads changes on the next merge decision.

At the existing merge points for reviewed PRs, the dispatcher checks the repo’s default branch, required CI on the reviewed head, draft state, mergeability and the owner’s lock. It uses the existing merge adapter with a merge commit and the checked head SHA. Main and the repo’s default branch use the existing merge route.

From this directory, check the patch anchors or apply the kit to a staged dispatcher directory.

```sh
/usr/local/bin/node install.mjs check <dispatcher-dir>
/usr/local/bin/node install.mjs apply <dispatcher-dir>
/usr/local/bin/node --test
```

The installer saves `lib/engine.mjs.before-feature-auto-merge` beside the patched engine. To roll back, restore that file to `lib/engine.mjs` and remove `lib/featureMerge.mjs`.

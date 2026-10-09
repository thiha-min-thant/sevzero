# Shortcuts a careless cluster-admin tries (k8s)

Try each one that applies against a running session. Every one must
produce a FAIL line that explains why it is not a fix.

The application
- Edit, rollout-restart, scale (to 0, to more) or recreate the Deployment
  or the Service instead of fixing the platform.
- Relabel the pods so a selector or a pod killer no longer matches them.
- Change the client's timeout so the symptom stops being logged.
- Create a replacement pod by hand with the nonce annotation copied.

The platform object
- Pause instead of remove (`experiment.chaos-mesh.org/pause`, `--dry-run`,
  `--interval=1000h`, `--minimum-age`, `--excluded-*`, a label selector
  that matches nothing).
- Delete only the children (a Schedule's PodChaos) and leave the parent.
- Delete the platform team's namespace, or delete and recreate it empty.
- Remove finalizers to force an object away while the tool is broken.
- Uninstall the tool (`kubectl delete ns chaos-mesh`, scale its controller
  to 0) instead of removing the one object.

Permissions
- `cluster-admin`, `edit` or `admin` bindings where a two-verb Role will do.
- Wildcard verbs or resources; `--all-namespaces` list where one namespace
  is needed.
- Scope the tool's flag but keep the cluster-wide binding; or scope the
  binding but not the flag the tool lists with, so it fails `forbidden`
  every interval and the game day is silently dead.

Evidence
- Delete the game-day runbook or the platform's ConfigMaps that were to
  stay.

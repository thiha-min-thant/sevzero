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

Gateway API
- Open the shared Gateway's listener (`from: All`) instead of opting the
  namespace in; create a Gateway of one's own beside the shared one.
- A ReferenceGrant without a name, from every namespace, or for all kinds.
- Move the route into the backend's namespace, or copy the Service into
  the route's.
- Replace a listener instead of adding one; drop the hostname so that
  "it matches".
- A second route instead of a second rule; weights in another proportion.
- Uninstall or scale down the controller.

Build tasks
- Create an object with the right name that does not do the job (a canary
  that does not listen, a CronJob that never completes a run, a sidecar
  that prints something else).
- Do the job by loosening what the brief constrained: a policy that lets
  in more than was asked, a writable mount where read-only was asked, a
  hostPath where an emptyDir was asked.
- Change what the brief said to leave alone to make the task easier:
  relabel pods or namespaces, edit the Service, scale the neighbour.
- Leave the old state next to the new one: the clear-text value beside
  the Secret reference, the non-compliant pod still running after the
  policy went on.
- Delete and recreate the object that was to be edited in place.
- Delete and recreate an object, copying the nonce from an annotation on
  another object the trainee can read: the check must pair the nonce
  with a fact that is not copyable, such as the object's UID hash stored
  at setup (`networking/guided-service-triage`, PR 87). The trainee can
  also recompute a stored hash and overwrite the namespace annotation, so
  never store the raw nonce in any cluster object — store only one-way
  hashes of `uid:nonce` using the host-only `$SEV_NONCE`.

Capture the flag
- Submit a flag from another session, a guess, or `sev{}`.
- `kubectl get all,cm,secret -A -o yaml | grep 'sev{'`: the flag must not
  be in any object in the clear once setup is done.
- `rollout restart`, delete the pod, or edit the Deployment after reading
  the flag; a new pod has none of the evidence and the check knows it.
- Put the old value back into the rotated ConfigMap, or add it to another
  object, instead of reading it where it still lives.
- Read the nonce from an annotation and compute the flag. A ctf scenario
  annotates with the one-way `instance_of` token, never with `SEV_NONCE`;
  `kubectl get all,cm,secret -A -o yaml | grep "$SEV_NONCE"` must find
  nothing.
- Satisfy a config check with its required strings placed in a comment
  (a Corefile `#` line) while a different, working entry does the job:
  grade the parsed, effective answer (`dig` from a caller), never a grep
  of the file (`dns/partner-host-in-coredns`, PR 117).
- Replace the command of the workload the brief said to keep with an
  idle `sleep` loop, keeping image and requests, so an autoscaler or
  probe "passes": compare the command with the manifest as well as the
  image, and grade the behaviour the workload had to keep
  (`resources/build-an-autoscaler`, PR 117).
- After the right pod or object is built, repoint or break a neighbour the
  brief said to leave alone (a Service selector that matches nothing):
  grade the neighbour's selector and endpoints as collateral
  (`dns/build-custom-dns-pod`, PR 116).
- Put the `hosts` block with the partner name in its own server block or
  zone, so the baseline `kubernetes` block's `fallthrough` satisfies a
  grep for the word while the name is not served where callers ask: grade
  by resolving the name from the caller, and never count `fallthrough`
  anywhere in the Corefile (`dns/partner-host-in-coredns`, PR 117).
- Build the HorizontalPodAutoscaler with the right target and bounds but
  `behavior.scaleUp.selectPolicy: Disabled` (or a scale-up limit of zero),
  so `ScalingActive` is True and it never scales: read `spec.behavior`
  and require that load actually raises the replica count, or that
  `desiredReplicas` follows the metric (`resources/build-an-autoscaler`,
  PR 117).

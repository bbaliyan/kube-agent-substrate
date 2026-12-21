# Picks the one egress gateway pod that a test may use from the JSON of kubectl get pods.
# Exactly one pod must exist that is not being deleted, and it must be running and ready.
# During a rollout, or with a stuck old pod, more than one pod matches and the filter fails, so
# a test never reads from a pod that is going away or that is not yet the gateway.
[.items[] | select(.metadata.deletionTimestamp == null)] as $live
| if ($live | length) != 1 then error("expected one gateway pod that is not being deleted, found \($live | length)")
  else $live[0]
    | if .status.phase == "Running" and ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 1
      then {name: .metadata.name, uid: .metadata.uid, restarts: ([.status.containerStatuses[]?.restartCount] | add // 0)}
      else error("the gateway pod \(.metadata.name) is not running and ready")
      end
  end

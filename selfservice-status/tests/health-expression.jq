(.api.vcluster.expected // ["frontend", "authn", "snowplow"]) as $exp
| (.api.childCause // null) as $c
| (try ((now - ($c.observedAt | fromdateiso8601)) > 300) catch true) as $old
| (if ($c | type) == "object" and (($c.message // "") != "") and ($c.state == "notReady" or $c.state == "unknown")
   then ((if $c.state == "notReady"
          then (if $old then ". Last known cause (read " + (if ($c.observedAt // "") == "" then "at an unknown time" else $c.observedAt end) + ", not refreshed since): "
                else ". Cause: " end) + (if ($c.source // "") != "" then $c.source + " is " else "" end) + ($c.reason // "not Ready") + ": " + $c.message
          else ". Installer: " + $c.message end)
         + (if ($c.message | test("lookup .* server misbehaving|no such host|i/o timeout"; "i"))
            then ". Hint: check tenant-isolation nodeResolverCIDRs and outgoing port 443."
            else "" end))
   else null end) as $ct
| if ((.api.childPods | type) == "object")
     and ((.api.childPods.components | type) == "object")
     and ((.api.vcluster.name // "") != "")
  then ([ $exp[] as $n | { name: $n, state: (.api.childPods.components[$n] // "Missing") } | select(.state != "Ready") ]) as $bad
       | if ($bad | length) == 0
         then (if ($exp | length) == 0 and $ct != null and $c.state == "notReady" and ($old | not)
               then { ready: true, message: ("no child portal is expected; the child installer reports: " + $ct[2:] | .[:1000]) }
               else {} end)
         else ("child portal not ready: "
               + ($bad | map(.name + (if .state == "Missing" then " has no pod yet" else " is not Ready" end)) | join(", "))) as $base
              | (if $ct != null then $ct
                 elif ($c | type) == "object" and $c.state == "ok" then ""
                 elif (($bad | any(.state == "Missing")) and ((.api.vcluster.createdAt // "") != "")) then " (child created " + .api.vcluster.createdAt + "; no cause reported)"
                 else "" end) as $why
              | { ready: false, reason: "Creating", message: (($base + $why) | .[:1000]) }
         end
  else empty
  end

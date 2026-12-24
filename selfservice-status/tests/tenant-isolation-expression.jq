if ((.api.tenantPolicy.on // false) == true) and ((.api.childFleet | type) == "object")
    then (.api.tenantPolicy.list // []) as $l
         | (.api.tenantPolicy.labelKey // "") as $k
         | (.api.tenantPolicy.labelValue // "") as $v
         | (.api.childFleet.nsLabels // {}) as $nl
         | (.api.tenantRules.covered // null) as $cov
         | [ (.api.childFleet.innerNamespaces // [])[] | select(. as $n | ($l | index($n)) == null) ] as $all
         | [ $all[] | select(. as $n | ($k != "" and ($nl[$n][$k] // null) == $v) | not) ] as $u
         | (if $cov == null then [] else [ ($all - $u)[] | select(. as $n | ($cov | index($n)) == null) ] end) as $m
         | { ok: ((($u | length) == 0) and (($m | length) == 0)),
             unknown: ($u | .[:64]),
             missingRule: ($m | .[:64]),
             closed: [],
             message: (if (($u | length) == 0) and (($m | length) == 0)
                       then "every namespace of the customer platform is a platform namespace or carries the tenant label, and every tenant namespace has its own rule"
                       else ((if ($u | length) > 0
                              then "treated as tenants and cut off from the platform: " + ($u | join(", ")) + ". If they belong to the platform, add them to tenantIsolation.tenantPolicy.platformNamespaces (and tenant-onboarding tenantNetworkIsolation.platformNamespaces)"
                                   + (if $k == "" then " (the host rule carries no tenant-label annotation: no namespace is recognised as a tenant)" else "" end)
                              else "" end)
                             + (if ($m | length) > 0
                                then (if ($u | length) > 0 then ". " else "" end) + "the rule for the tenant's own namespace is missing: " + ($m | join(", ")) + ". These tenants cannot reach their own namespace until tenant-onboarding tenantNetworkIsolation is switched on"
                                else "" end)) | .[:500]
                       end) }
    else empty
    end

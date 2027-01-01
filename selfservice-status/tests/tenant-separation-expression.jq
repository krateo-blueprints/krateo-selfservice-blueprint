if ((.api.tenantPolicy | type) == "object") and (.api.tenantPolicy.read == true)
    then .api.tenantPolicy as $t
         | ($t.notes // {}) as $n
         | (if $t.on != true then "off" elif $n["krateo.io/separation"] == "kept" then "kept" else "on" end) as $s
         | ($n["krateo.io/separation-end-entry"] // "") as $e
         | ($n["krateo.io/separation-key"] == "set") as $named
         | { state: $s,
             endEntry: $e,
             wouldBeTenants: (if $t.on == true then []
                              else [ (.api.childFleet | if type == "object" then .innerNamespaces else null end // [])[] | select(. as $x | (($t.list // []) | index($x)) == null) ] | .[:64] end),
             message: ([ (if $s == "kept"
                          then (if $named then "The separation of the teams stays: the platform key child-tenancy-tenants names this platform, but " + (if $n["krateo.io/separation-internet"] == "off" then "its tenant isolation isn't complete" else "the parent sign-in is off (platform key parent-sso-enabled)" end)
                                else "The separation of the teams is still on. The platform key child-tenancy-tenants doesn't name this platform any more. To end the separation, add this entry to the platform key child-tenancy-ended: " + $e end)
                          else empty end),
                         (if $n["krateo.io/separation-internet"] == "off"
                          then "The teams' programs have no internet access until the platform key tenant-isolation is enabled, with podCIDRs"
                          else empty end),
                         (($n["krateo.io/separation-ignored-entries"] // empty)
                          | "The entry " + . + " of child-tenancy-ended is not used: "
                            + (if $s == "kept" and ($named | not) then "it isn't the entry for this separation" else "the platform key child-tenancy-tenants names this platform" end)),
                         (($n["krateo.io/separation-unreadable-entries"] // empty)
                          | "Entries of child-tenancy-ended that can't be read and are not used: " + . + ". An entry is <owner>.<instance>/<uid>"),
                         (($n["krateo.io/separation-ignored-namespaces"] // empty)
                          | "Not used in child-tenancy-own-namespaces: " + . + ". Only an exact namespace name counts, and none that starts with tenant- or team-"),
                         (($n["krateo.io/separation-unreadable-namespaces"] // empty)
                          | "Entries of child-tenancy-own-namespaces that can't be read and are not used: " + . + ". An entry is <owner>.<instance>/<namespace>"),
                         (($n["krateo.io/separation-setting-off"] // empty)
                          | "The setting " + . + " has no effect on this platform while the separation stays") ] | join(". ") | .[:1200]) }
    else empty
    end

if ((.api.vcluster.name // "") != "") and ((.api.childFleet | type) == "object")
then (.api.vcluster.expected // ["frontend", "authn", "snowplow"]) as $exp
     | ((.api.childFleet.presentApps // []) as $have | [ $exp[] | select(. as $n | ($have | index($n)) == null) ]) as $miss
     | .api.childFleet.platform
     | .total += ($miss | length)
     | .notReady += ($miss | length)
     | .notReadyPods = ((.notReadyPods + ($miss | map({ namespace: "krateo-system", name: ., count: 1, reason: "NoPod" }))) | .[:50])
     | .installing = (($miss | length) > 0)
else empty
end

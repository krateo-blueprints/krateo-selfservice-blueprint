if ((.api.vcluster.name // "") != "") and ((.api.childFleet | type) == "object")
then .api.childFleet.byComposition
else empty
end

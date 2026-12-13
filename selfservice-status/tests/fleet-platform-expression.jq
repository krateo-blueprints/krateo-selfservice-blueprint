if ((.api.vcluster.name // "") != "") and ((.api.childFleet | type) == "object")
then .api.childFleet.platform
else empty
end

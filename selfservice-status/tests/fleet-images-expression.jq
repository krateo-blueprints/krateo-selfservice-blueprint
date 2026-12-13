if ((.api.vcluster.name // "") != "") and ((.api.childFleet | type) == "object")
then .api.childFleet.images
else empty
end

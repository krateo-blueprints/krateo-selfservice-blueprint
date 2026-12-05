if ((.api.childPods | type) == "object")
     and ((.api.childPods.ready | type) == "boolean")
     and ((.api.vcluster.name // "") != "")
then (if .api.childPods.ready
      then {}
      else {ready: false, reason: "Creating", message: .api.childPods.message}
      end)
else empty
end

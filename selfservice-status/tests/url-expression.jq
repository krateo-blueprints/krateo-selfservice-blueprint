(.api.portal.items[0].spec.hostnames[0] // "") as $h
| if $h == "" then "" else "https://" + $h end

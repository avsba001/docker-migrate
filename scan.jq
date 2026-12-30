map(
 . as $c | (.Config.Labels // {}) as $l |
 ($l["com.docker.compose.project"] // "") as $p |
 ($l["com.docker.compose.project.working_dir"] // "") as $w |
 ($l["com.docker.compose.project.config_files"] // "") as $files |
 (if ([.Name[1:],$p,$w,$files,($l|keys[]),(.Mounts[]?.Source)] |
 any(. // "" | test("(^|/|\\.)1panel([./_-]|$)";"i"))) then "1Panel?"
 elif $p!="" then "Compose"
 elif (.Config.Labels["docker-migrate.source"]=="cli") then "CLI"
 else "Unknown" end) as $src |
 {id:.Id,name:.Name[1:],source:$src,project:$p,service:$l["com.docker.compose.service"],
 default:($src=="Compose" or $src=="CLI"),state:.State.Status,image:.Config.Image,
 networks:((.NetworkSettings.Networks//{})|keys),
 deps:(($l["com.docker.compose.depends_on"]//""|split(",")|map(split(":")[0]))+
 [(.HostConfig.Links[]?|split(":")[0]|ltrimstr("/"))]),
 files:([$files|split(",")[]|select(length>0)] + (if $w!="" then [$w+"/.env"] else [] end)),
 mounts:([.Mounts[]? | {type:.Type,path:.Source,volume:.Name,to:.Destination,rw:.RW}] | sort_by(.to,.path)),
 layerBytes:.SizeRw}) | sort_by(.name)

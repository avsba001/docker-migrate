# Build a Docker Engine create request. Pin even anonymous volumes by name.
. as $c |
.Config + {Image:$image, HostConfig:(.HostConfig |
 del(.ConsoleSize,.ContainerIDFile) |
 .RestartPolicy={Name:"no",MaximumRetryCount:0} |
 .NetworkMode=(if .NetworkMode=="default" then "bridge" else .NetworkMode end) |
 .Mounts=((.Mounts//[])|map(. as $mount | if .Type=="volume" then
 .Source=([$c.Mounts[]|select(.Destination==$mount.Target)|.Name][0]) |
 .VolumeOptions.NoCopy=true else . end)) |
 .Binds=((.Binds//[])|map(. as $b | split(":") as $v |
 if ($v|length)==1 or (($v|length)==2 and ($v[1]|startswith("/")|not)) then
 ([$c.Mounts[]|select(.Destination==$v[0])|.Name][0])+":"+$b else . end)) |
 . as $host |
 .Binds += [$c.Mounts[] | select(.Type=="volume") | . as $m |
 select(any($host.Binds[];split(":")[1]==$m.Destination)|not) |
 select(any($host.Mounts[];.Target==$m.Destination)|not) |
 .Name+":"+.Destination+":"+(if .RW then "rw" else "ro" end)+",nocopy"]),
 NetworkingConfig:{EndpointsConfig:((.NetworkSettings.Networks//{})|with_entries(
 .value |= ({Aliases,IPAMConfig,DriverOpts,GwPriority}|with_entries(select(.value!=null)))))}}

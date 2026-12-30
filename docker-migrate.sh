#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
readonly scan_filter='map(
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
'
readonly plan_filter='def overlaps($a;$b): $a==$b or ($a|startswith($b+"/")) or ($b|startswith($a+"/")) or $a=="/" or $b=="/";
. as $all |
map(select(.name as $n|$names|index($n))) as $yes |
($all-$yes) as $no |
{selected:$yes,
 dependencies: [ $yes[] as $c | $c.deps[] as $d |
 select(any($yes[]; .name==$d or (.project==$c.project and .service==$d))|not) |
 {container:$c.name,requires:$d,candidates:[$no[]|select(.name==$d or (.project==$c.project and .service==$d))|.name]} ],
 sharedNetworks:([$yes[].networks[]] | unique - (unique - [$no[].networks[]])),
 shared:[$yes[] as $c | $c.mounts[] as $m | $no[] as $u | $u.mounts[] |
 select(.path!=null and $m.path!=null and overlaps(.path;$m.path)) |
 {selected:$c.name,other:$u.name,path:.path,writer:(.rw and ($u.state!="exited" and $u.state!="created"))}]}
'
readonly order_filter='def order:
 if length==0 then empty
 else . as $pending | [.[] | . as $c | select(
  all($c.deps[]; . as $d | all($pending[]; .name!=$d and (.project!=$c.project or .service!=$d)))
 )] as $ready |
 if ($ready|length)==0 then error("circular dependency")
 else ($ready[].id, (($pending-$ready)|order)) end end;
.selected|map(select(.state=="running"))|order
'
readonly create_filter='# Build a Docker Engine create request. Pin even anonymous volumes by name.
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
'

die(){ echo "错误 $*" >&2; exit 1; }
usage(){ echo "docker-migrate.sh scan [--json] | select PLAN | plan NAME... | backup [PLAN [OUT.tar.zst]] | preview [FILE] | verify [FILE] | restore [FILE] | deps"; }
cmd=${1:-help}
case $cmd in
 help|-h|--help) usage; exit;;
 deps) apt-get update; exec apt-get install -y jq curl zstd tar coreutils util-linux;;
esac
case $cmd in
 backup|restore|preview|verify)
  command -v zstd >/dev/null || die "请先运行 deps 安装 zstd";;
esac
if [[ $cmd == backup ]]; then
 output=${3:-docker-backup-$(date +%Y%m%d-%H%M%S).tar.zst}
 [[ $output == *.tar.zst && ! -e $output && ! -L $output ]] || die "指定未使用的 .tar.zst 文件名"
 output=$(realpath -m -- "$output")
 tmp=$(mktemp -d "$(dirname "$output")/.dm.XXXXXXXX")
else
 tmp=$(mktemp -d)
 tmp=$(realpath "$tmp")
fi
cleanup(){
 local rc=$?
 if ((rc != 0)) && [[ $cmd == backup && -s $tmp/stopped ]]; then
  echo "备份流程中断，请勿重装。核实依赖后可按以下顺序恢复本次已停止的容器：" >&2
  tac "$tmp/stopped" | while read -r stopped; do printf 'docker start %q\n' "$stopped"; done >&2
 fi
 rm -rf -- "$tmp"
}
trap cleanup EXIT
unset DOCKER_CONTEXT DOCKER_API_VERSION
export DOCKER_HOST=unix:///var/run/docker.sock
strict_tar(){
 local rc=0
 tar "$@" 2>"$tmp/tar.log" || rc=$?
 if [[ -s $tmp/tar.log ]]; then cat "$tmp/tar.log" >&2; die "归档警告，需要检查"; fi
 ((rc==0)) || die "归档失败"
}
scan(){
 docker ps -aq --no-trunc > "$tmp/ids"
 : > "$tmp/raw"
 while read -r id; do docker container inspect --size "$id" | jq -ce '.[0]' >> "$tmp/raw"; done < "$tmp/ids"
 jq -s "$scan_filter" "$tmp/raw" > "$tmp/list"
}
show(){
 jq -r '.[]|[.name,.source,.state,.project,(.layerBytes//0|tostring),.image]|@tsv' "$tmp/list"
}
makeplan(){
 jq --argjson names "$1" "$plan_filter" "$tmp/list" > "$tmp/plan"
}
pick(){
 [[ -t 0 && -t 1 ]] || die "请使用交互终端"
 mapfile -t rows < <(show)
 n=${#rows[@]}; ((n)) || die "没有容器"
 mapfile -t defaults < <(jq -r '.[]|if .default then 1 else 0 end' "$tmp/list")
 flags=("${defaults[@]}"); i=0
 while :; do
  printf '\033[H\033[2J↑↓ 移动  Space 选择  P 项目  I 挂载  A 全选  N 清空  D 默认  Enter 审阅  Q 退出\n    名称 来源 状态 项目 可写层字节 镜像\n'
  h=$(tput lines 2>/dev/null || echo 24); h=$((h>6?h-4:2)); start=$((i/h*h))
  for ((j=start;j<n && j<start+h;j++)); do
   mark=' '; box=' '; if ((j==i)); then mark='>'; fi
   if ((flags[j])); then box=x; fi
   printf '%s[%s] %s\n' "$mark" "$box" "${rows[j]}"
  done
  read -rsn1 k
  if [[ $k == $'\e' ]]; then read -rsn2 -t 1 k || continue; fi
  case "$k" in
   '[A'|k) i=$(((i+n-1)%n));;
   '[B'|j) i=$(((i+1)%n));;
   ' ') flags[i]=$((1-flags[i]));;
   a|A|N|n) for ((j=0;j<n;j++)); do [[ ${k,,} == a ]] && flags[j]=1 || flags[j]=0; done;;
   d|D) flags=("${defaults[@]}");;
   p|P) v=$((1-flags[i]))
    while read -r j; do flags[j]=$v; done < <(jq -r --argjson i "$i" '.[$i].project as $p|to_entries[]|select($p!="" and .value.project==$p)|.key' "$tmp/list");;
   i|I) jq ".[$i]" "$tmp/list"; read -rp "回车继续" _;;
   q|Q) exit;;
   '') names=$(printf '%s\n' "${flags[@]}" | jq -Rs --slurpfile l "$tmp/list" 'split("\n")|to_entries|map(select(.value=="1")|$l[0][.key].name)')
    [[ $names != '[]' ]] || continue
    makeplan "$names"; jq . "$tmp/plan"
    read -rp "输入 + 追加已识别依赖，YES 保存当前选择，其他返回 " ans
    if [[ $ans == + ]]; then
     while read -r j; do flags[j]=1; done < <(jq -r --slurpfile p "$tmp/plan" '[$p[0].dependencies[].candidates[]] as $d|to_entries[]|select(.value.name as $n|$d|index($n))|.key' "$tmp/list")
    elif [[ $ans == YES ]]; then
     (set -C; cat "$tmp/plan" > "$1"); return
    fi;;
  esac
 done
}
attrs=(--numeric-owner --acls --xattrs '--xattrs-include=*' --selinux)
confirm(){
 read -rp "$1 输入 YES 确认 " a
 [[ $a == YES ]] || die "操作取消"
}
checkplan(){
 scan
 makeplan "$(jq -ce '[.selected[].name]|select(length>0)' "$1")"
 # Writable layer size changes during normal use.
 diff -u <(jq -S 'del(.selected[].layerBytes)' "$1") <(jq -S 'del(.selected[].layerBytes)' "$tmp/plan") || die "环境变化，重新选择"
 jq -e 'all(.shared[];.writer!=true)' "$tmp/plan" >/dev/null || die "未选容器可能写入共享路径"
 jq -s --slurpfile p "$tmp/plan" '[.[]|select(.Id as $id|any($p[0].selected[];.id==$id))]' "$tmp/raw" > "$tmp/containers"
 jq -e 'all(.[];
 (.State.Status|IN("running","exited","created")) and
 (.HostConfig.AutoRemove!=true) and
 ((.HostConfig.VolumesFrom//[]|length)==0) and
 ((.HostConfig.Links//[]|length)==0) and
 ([.HostConfig.NetworkMode,.HostConfig.IpcMode,.HostConfig.PidMode]|all(.//""|startswith("container:")|not)) and
 (.Config.Labels["com.docker.swarm.service.id"]==null) and
 all(.Mounts[]?;(.Type=="bind" or .Type=="volume") and (.Source|test("[[:cntrl:]]")|not)))' "$tmp/containers" >/dev/null || die "不支持自动删除、Swarm、共享命名空间、特殊挂载或异常状态"
}
safe_path(){
 [[ $1 == /* && $1 != *$'\n'* && $1 != *$'\t'* && $(realpath -m -- "$1") == "$1" ]] || die "路径含链接或不规范 $1"
 case "$1" in /|/etc|/home|/root|/usr|/var|/var/lib|/opt|/tmp|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|/run|/run/*|/var/run/*) die "拒绝系统目录或运行时挂载 $1";; esac
}
backup(){
 checkplan "$1"
 dir=$(realpath -m "$2")
 [[ ! -e $dir ]] || die "请指定新目录"
 jq '.selected|map({name,state,mounts,files})' "$tmp/plan"
 jq '{dependencies,shared,sharedNetworks}' "$tmp/plan"
 : > "$tmp/paths"
 jq -r '.selected[].mounts[]|select(.type=="bind")|.path' "$tmp/plan" > "$tmp/binds"
 jq -e 'all(.selected[].files[];test("[[:cntrl:]]")|not)' "$tmp/plan" >/dev/null
 jq -r '.selected[].files[]' "$tmp/plan" | while read -r f; do
  if [[ -f $f ]]; then echo "$f" >> "$tmp/binds"; else echo "未找到关联文件 $f" >&2; fi
 done
 jq -r '[.selected[].mounts[]|select(.type=="volume")|.volume]|unique[]' "$tmp/plan" > "$tmp/vols"
 : > "$tmp/volmeta"
 while read -r v; do
  docker volume inspect "$v" | jq -ce '.[0]|select(.Driver=="local" and (.Options//{}|length)==0)' >> "$tmp/volmeta" || die "需要单独处理卷 $v"
 done < "$tmp/vols"
 jq -s . "$tmp/volmeta" > "$tmp/volumes.json"
 jq -r '.[].Mountpoint' "$tmp/volumes.json" >> "$tmp/binds"
 LC_ALL=C sort -u "$tmp/binds" > "$tmp/sorted"
 while IFS= read -r p; do
  safe_path "$p"
  [[ -f $p || -d $p ]] || die "来源不存在或不是普通文件/目录 $p"
  [[ $dir/ != "$p/"* && $tmp/ != "$p/"* ]] || die "备份或工作目录与数据重叠"
  while IFS= read -r prev; do [[ $p/ != "$prev/"* ]] || continue 2; done < "$tmp/paths"
  printf '%s\n' "$p" >> "$tmp/paths"
 done < "$tmp/sorted"
 : > "$tmp/net"
 while read -r net; do
  docker network inspect "$net" | jq -ce '.[0]|select(.Driver=="bridge" and .Scope=="local")|del(.Containers,.Peers)' >> "$tmp/net" || die "不支持的网络 $net"
 done < <(jq -r '[.selected[].networks[]]|unique[]|select(IN("bridge","host","none")|not)' "$tmp/plan")
 jq -s . "$tmp/net" > "$tmp/networks.json"
 # Refuse bind mounts that include Docker internals, even through a parent.
 rootdir=$(docker info --format '{{.DockerRootDir}}')
 while IFS= read -r p; do
  [[ $rootdir/ != "$p/"* && /var/lib/containerd/ != "$p/"* ]] || die "不能打包整个 Docker 存储"
 done < "$tmp/paths"
 echo "去重后挂载与编排文件大小（字节，不含镜像）"
 du -sb --files0-from=<(tr '\n' '\0' < "$tmp/paths") -c | tee "$tmp/usage"
 bytes=$(awk 'END{print $1}' "$tmp/usage")
 layerbytes=$(jq '[.[].SizeRw//0]|add//0' "$tmp/containers")
 free=$(df -B1 --output=avail "$tmp" | tail -1)
 need=$((2*bytes+3*layerbytes+16777216))
 echo "预计临时空间需求 $need 字节，可用 $free 字节"
 ((free>=need)) || die "预计空间不足，换用更大的输出分区"
 docker info --format '{{.DockerRootDir}}' > "$tmp/root"
 docker version --format '{{.Server.Version}} {{.Server.Arch}}' > "$tmp/engine"
 : > "$tmp/references"
 while read -r id image; do
  digest=$(docker image inspect "$image" | jq -er '.[0].RepoDigests[0] // "-"')
  [[ $digest != - ]] || echo "注意 $id 无仓库摘要，目标必须预装 $image" >&2
  echo "$id $image $digest" >> "$tmp/references"
 done < <(jq -r '.[]|[.Id,.Image]|@tsv' "$tmp/containers")
 confirm "请确认外部写入已暂停、依赖和路径已审阅。将停止所选业务，打包后可选择重启。"
 checkplan "$1"
 mkdir -m700 -- "$dir"
 cp "$tmp"/{plan,paths,volumes.json,networks.json,root,engine,containers,references} "$dir/"
 cd "$dir"
 jq -r "$order_filter" plan > "$tmp/order"
 tac "$tmp/order" > running
 if [[ -s running ]]; then
  mapfile -t ids < running
  for id in "${ids[@]}"; do
   docker stop -t 120 "$id"
   printf '%s\n' "$id" >> "$tmp/stopped"
  done
  docker container inspect "${ids[@]}" | jq -e 'all(.[];.State.Status=="exited" and .State.OOMKilled!=true and (.State.ExitCode|IN(0,143)))' >/dev/null || die "容器退出异常，禁止重装"
 fi
 mkdir changes
 api=$(docker version --format '{{.Server.APIVersion}}')
 while read -r id; do
  [[ $(docker container inspect -f '{{.State.Running}}' "$id") == false ]] || die "容器仍在运行"
  docker diff "$id" > "$tmp/diff"
  mkdir "changes/$id"
  : > "changes/$id/paths"
  idx=0
  # Capture added subtrees only once. Never copy a changed base directory recursively.
  LC_ALL=C sort -k2 "$tmp/diff" > "$tmp/sorted-diff"
  while IFS= read -r line; do
   kind=${line:0:1}; path=${line:2}
   [[ $path == /* && $path != / && $path != *'/../'* && $path != */.. && $path != *'/./'* && $path != *//* && $path != *:* && $path != *[[:cntrl:]]* ]] || die "无法安全处理变更 $line"
   [[ $kind == A || $kind == C ]] || die "不支持删除记录或特殊变更 $line，请先将数据持久化到卷"
   parent=${path%/*}
   while [[ -n $parent ]]; do
    if grep -Fqx "A $parent" "$tmp/diff"; then continue 2; fi
    parent=${parent%/*}
   done
   if [[ $kind == C ]]; then
    if awk -v p="$path/" 'index(substr($0,3),p)==1{found=1} END{exit !found}' "$tmp/diff"; then continue; fi
    # Inspect the object type without archiving the contents of an image directory.
    stat64=$(curl -fsSI --unix-socket /var/run/docker.sock -G --data-urlencode "path=$path" "http://localhost/v$api/containers/$id/archive" | awk 'tolower($1)=="x-docker-container-path-stat:"{print $2}' | tr -d '\r')
    mode=$(printf %s "$stat64" | base64 -d | jq -er '.mode')
    if ((mode & 2147483648)); then
     case $path in
      /run/postgresql|/var/run/postgresql)
       echo "提示 ${id:0:12} 忽略 PostgreSQL 运行目录本身的属性变化 $path，保留文件和挂载检查" >&2
       continue;;
      *) die "容器 ${id:0:12} 目录属性变更需人工处理 $path";;
     esac
    fi
   fi
   idx=$((idx+1))
   printf '%s\n' "$path" >> "changes/$id/paths"
   docker cp -a "$id:$path" "changes/$id/$idx"
  done < "$tmp/sorted-diff"
 done < <(jq -r '.selected[].id' plan)
 strict_tar "${attrs[@]}" -cpf changes.tar -C changes .
 sed 's,^/,,' paths | tr '\n' '\0' > "$tmp/rel"
 strict_tar "${attrs[@]}" --sparse -cpf data.tar -C / --null -T "$tmp/rel"
 strict_tar "${attrs[@]}" -df data.tar -C /
 scan
 makeplan "$(jq '[.selected[].name]' plan)"
 jq -e 'all(.selected[];.state=="exited" or .state=="created") and all(.shared[];.writer!=true)' "$tmp/plan" >/dev/null
 diff <(jq -S 'del(.selected[].layerBytes,.selected[].state)' plan) <(jq -S 'del(.selected[].layerBytes,.selected[].state)' "$tmp/plan")
 sha256sum "${files[@]}" > SHA256SUMS
 verify .
 strict_tar -cf - SHA256SUMS "${files[@]}" | zstd -q --check -T2 -o "$tmp/package"
 zstd -qt "$tmp/package"
 ln -T "$tmp/package" "$output"
 echo "打包完成。请在包外独立保存以下 SHA-256"
 sha256sum "$output"
 if [[ -s running ]]; then
  echo "1 重新启动原本运行的所选容器（测试）"
  echo "2 保持停机（正式迁移，默认）"
  read -rp "请选择 [2] " answer || answer=2
  if [[ $answer == 1 ]]; then
   echo "源端将重新运行，正式迁移前必须重新停写打包。"
   while read -r id; do docker start "$id"; done < "$tmp/order"
  else
   echo "所选容器保持停止。"
  fi
 fi
}
files=(plan paths volumes.json networks.json root engine containers running references changes.tar data.tar)
verify(){
 (cd "$1"
 for f in SHA256SUMS "${files[@]}"; do [[ -f $f && ! -L $f ]] || die "缺少或异常 $f"; done
 diff <(printf '%s\n' "${files[@]}") <(cut -c67- SHA256SUMS)
 sha256sum --strict -c SHA256SUMS
 tar -tf data.tar >/dev/null
 tar -tf changes.tar >/dev/null
 jq -e '.selected|length>0' plan >/dev/null)
}
post(){
 curl --fail-with-body -sS --unix-socket /var/run/docker.sock -H 'Content-Type: application/json' --data-binary @- "http://localhost/v$api/$1"
}
restore(){
 cd "$1"
 [[ $(cat root) == "$(docker info --format '{{.DockerRootDir}}')" ]] || die "Docker 根目录不同"
 local source_version source_arch target_version target_arch extra
 read -r source_version source_arch extra < engine
 [[ -n $source_arch && -z $extra ]] || die "备份中缺少有效 Docker 架构信息"
 read -r target_version target_arch <<< "$(docker version --format '{{.Server.Version}} {{.Server.Arch}}')"
 [[ $source_arch == "$target_arch" ]] || die "CPU 架构不同 $source_arch → $target_arch"
 api=$(docker version --format '{{.Server.APIVersion}}')
 [[ $api =~ ^1\.([0-9]+)$ ]] || die "无法识别目标 Docker API $api"
 local minor=$((10#${BASH_REMATCH[1]}))
 ((minor>=41)) || die "目标 Docker API 低于工具兼容下限 1.41"
 echo "Docker Engine $source_version → $target_version ($target_arch, API $api)"
 if [[ $source_version != "$target_version" ]]; then
  echo "警告：Docker 版本不同。目标可能不支持源配置，请先隔离试恢复并验证业务。" >&2
 fi
 if ((minor<48)); then
  jq -e 'all(.[]; .EnableIPv4!=false)' networks.json >/dev/null || die "旧 API 无法还原禁用 IPv4 的网络"
  jq -e 'all(.[].NetworkSettings.Networks[]?; (.GwPriority//0)==0)' containers >/dev/null || die "旧 API 无法还原网关优先级"
 fi
 if ((minor<45)); then
  jq -e 'all(.[].HostConfig.Mounts[]?; (.VolumeOptions.Subpath//"")=="")' containers >/dev/null || die "旧 API 无法还原卷子路径"
  jq -e 'all(.[]; (.NetworkSettings.Networks|length)<=1)' containers >/dev/null || die "旧 API 不支持创建时配置多个网络"
 fi
 docker ps -a --format '{{.Names}}' > "$tmp/existing"
 docker volume ls -q > "$tmp/vols"
 docker network ls --format '{{.Name}}' > "$tmp/nets"
 jq -r '.selected[].name' plan > "$tmp/new"
 jq -r '.[].Name' volumes.json > "$tmp/newvols"
 jq -r '.[].Name' networks.json > "$tmp/newnets"
 for pair in 'existing new' 'vols newvols' 'nets newnets'; do
  read -r old new <<< "$pair"
  if grep -Fxf "$tmp/$old" "$tmp/$new"; then die "同名资源冲突，拒绝覆盖"; fi
 done
 while IFS= read -r p; do
  safe_path "$p"
  [[ ! -e $p && ! -L $p ]] || die "目标已存在 $p"
 done < paths
 jq '.selected|map({name,image,state,mounts})' plan
 confirm "仅恢复可信备份。确认已核对独立摘要、主机路径及依赖？"
 while read -r id image digest; do
  if ! docker image inspect "$image" >/dev/null 2>&1; then
   [[ $digest =~ ^[a-zA-Z0-9][a-zA-Z0-9._:/-]*@sha256:[0-9a-f]{64}$ ]] || die "请预装原镜像 $image"
   docker pull "$digest"
  fi
  docker image inspect "$image" | jq -e --arg img "$image" '.[0].Id==$img' >/dev/null || die "镜像 ID 不一致"
 done < references
 mkdir "$tmp/changes"
 strict_tar "${attrs[@]}" --same-owner -xpf changes.tar -C "$tmp/changes"
 while read -r net; do
  jq --arg n "$net" '.[]|select(.Name==$n)|{Name,Driver,Internal,Attachable,EnableIPv6,EnableIPv4,IPAM,Options,Labels}|with_entries(select(.value!=null))' networks.json | post networks/create
 done < "$tmp/newnets"
 while read -r v; do
  jq --arg v "$v" '.[]|select(.Name==$v)|{Name,Driver,Labels}' volumes.json | post volumes/create | jq -e --arg v "$v" --slurpfile expected volumes.json '.Mountpoint==($expected[0][]|select(.Name==$v)|.Mountpoint)' >/dev/null
  # Docker precreates _data. tar -k preserves its default permissions.
  # Remove only this newly created, verified empty directory so tar can restore its metadata.
  mountpoint=$(jq -er --arg v "$v" '.[]|select(.Name==$v)|.Mountpoint' volumes.json)
  [[ $mountpoint == "$(cat root)/volumes/$v/_data" ]] || die "非标准卷目录 $mountpoint"
  grep -Fxq -- "$mountpoint" paths || die "缺少卷目录 $mountpoint"
  rmdir -- "$mountpoint" || die "新建卷目录非空或正在使用 $mountpoint"
 done < "$tmp/newvols"
 strict_tar "${attrs[@]}" --same-owner --same-permissions --keep-old-files -xpf data.tar -C /
 strict_tar "${attrs[@]}" -df data.tar -C /
 while read -r id image digest; do
  jq --arg id "$id" '.[]|select(.Id==$id)' containers > "$tmp/one"
  name=$(jq -r '.Name[1:]' "$tmp/one")
  jq --arg image "$image" "$create_filter" "$tmp/one" | post "containers/create?name=$name" | jq -e '.Id'
  docker container inspect "$name" | jq -e --slurpfile old "$tmp/one" '
   def mounts: [.Mounts[]?|{Type,Name,Source,Destination,RW}]|sort_by(.Destination);
   (.[0]|mounts)==($old[0]|mounts) and (.[0].NetworkSettings.Networks|keys)==($old[0].NetworkSettings.Networks|keys)' >/dev/null || die "挂载或网络不一致 $name"
  idx=0
  while IFS= read -r path; do
   idx=$((idx+1))
   docker cp -a "$tmp/changes/$id/$idx" "$name:$path"
  done < "$tmp/changes/$id/paths"
 done < references
 while read -r name; do
  policy=$(jq -r --arg n "$name" '.[]|select(.Name=="/"+$n)|.HostConfig.RestartPolicy|if .Name=="on-failure" and .MaximumRetryCount>0 then "on-failure:"+(.MaximumRetryCount|tostring) else (.Name//"no") end' containers)
  docker update --restart="${policy:-no}" "$name"
 done < "$tmp/new"
 tac running | while read -r id; do jq -r --arg id "$id" '.selected[]|select(.id==$id)|.name' plan; done > "$tmp/start"
 while read -r name; do docker start "$name"; done < "$tmp/start"
 while read -r name; do
  for ((i=0;i<60;i++)); do
   state=$(docker container inspect "$name"|jq -r '.[0].State|if .Running then (.Health.Status//"running") else .Status end')
   [[ $state == starting ]] || break
   sleep 2
  done
  [[ $state == healthy || $state == running ]] || die "$name 状态异常 $state"
 done < "$tmp/start"
 echo "已恢复容器，请检查应用、数据库和外部依赖。请保留原始备份包。"
}
unpack(){
 local package=${1:-} index
 if [[ -z $package ]]; then
  shopt -s nullglob
  local packages=(./*.tar.zst)
  ((${#packages[@]})) || die "当前目录没有 .tar.zst 文件"
  for index in "${!packages[@]}"; do printf '%d) %q\n' "$((index+1))" "${packages[index]}"; done
  read -rp "选择备份包编号 " index
  [[ $index =~ ^[1-9][0-9]{0,5}$ ]] && ((index<=${#packages[@]})) || die "无效编号"
  package=${packages[index-1]}
 fi
 [[ -f $package ]] || die "备份包不存在"
 package=$(realpath -- "$package")
 sha256sum "$package"
 mkdir "$tmp/unpacked"
 # Only accept the ordered, flat set of regular files generated by backup.
 zstd -qdc "$package" | strict_tar -tvf - --numeric-owner --quoting-style=escape > "$tmp/listing"
 awk 'substr($1,1,1)!="-" || NF!=6 {exit 1} {print $NF}' "$tmp/listing" > "$tmp/members" || die "包内含非法成员"
 diff <(printf '%s\n' SHA256SUMS "${files[@]}") "$tmp/members" || die "备份包结构错误"
 zstd -qdc "$package" | strict_tar --no-same-owner --no-same-permissions -xkf - -C "$tmp/unpacked" SHA256SUMS "${files[@]}"
 verify "$tmp/unpacked"
 cat "$tmp/unpacked/references"
 jq '.selected|map({name,image,state,mounts})' "$tmp/unpacked/plan"
}
case $cmd in
 scan) scan; if [[ ${2:-} == --json ]]; then cat "$tmp/list"; else show; fi;;
 plan)
  shift
  (( $# )) || die "请指定容器名称"
  scan
  names=$(jq -cn --args '$ARGS.positional|unique' "$@")
  makeplan "$names"
  jq -e --argjson names "$names" '([.selected[].name]|sort)==$names' "$tmp/plan" >/dev/null || die "存在未找到的容器"
  cat "$tmp/plan";;
 select) scan; pick "${2:?PLAN}";;
 backup|restore)
  ((EUID==0)) || die "请用 root 执行"
  exec 9>/run/docker-migrate.lock; flock -n 9 || die "已有迁移任务"
  if [[ $cmd == backup ]]; then
   planfile=${2:-}
   if [[ -z $planfile ]]; then scan; planfile=$tmp/choice; pick "$planfile"; fi
   backup "$planfile" "$tmp/stage"
  else
   unpack "${2:-}"
   restore "$tmp/unpacked"
  fi;;
 verify|preview) unpack "${2:-}";;
 *) usage; exit 2;;
esac

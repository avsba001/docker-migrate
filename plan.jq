def overlaps($a;$b): $a==$b or ($a|startswith($b+"/")) or ($b|startswith($a+"/")) or $a=="/" or $b=="/";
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

#!/bin/zsh
# Records the pipelines an edition builds and writes them to the shader
# folder's pipelines-<edition>.txt, the list the shader warm-up builds before
# the game starts (gpu::warmup_start, README "Translating the shaders").
#
#   tools/shaderprep/record_pipelines.sh <2019|2017> "<game library folder>" [work folder]
#
# Seven headless runs, four at a time, each in a container of its own under
# the work folder (default build/pipelines-<edition>): attract with no input
# (the demos drive every course) and a race on each course
# (tools/shaderprep/pipelines/*.txt: Quick Race, steering right n times at
# track select; the order is Daytona, Three Seven, Lakeside Castle, Dinosaur
# Canyon, Metro City, Seaside Street Galaxy in both editions). The lines found
# are added to the existing list. About 25 minutes on an M3 Max.
set -eu
edition=$1
content=$2
repo=${0:A:h:h:h}
prepared=$repo/build/mac-host/prepared
work=${3:-$repo/build/pipelines-$edition}
cache=$prepared/DCUSA$edition.cache
list=$prepared/shaders/pipelines-$edition.txt
[[ -f $cache ]] || { echo "no $cache"; exit 1 }
mkdir -p $work
run() {  # name, last present
    local dir=$work/$1
    rm -rf $dir && mkdir -p $dir && cp $cache $dir/
    (cd $dir && DCUSA_METAL=1 DCUSA_PAD=0 DCUSA_BOOT_PACE=0 \
        DCUSA_PAD_SCRIPT=$repo/tools/shaderprep/pipelines/$1.txt DCUSA_PAD_SCRIPT_FROM=attract \
        DCUSA_EXIT_AT=$2 DCUSA_SHADERS=$prepared/shaders \
        $repo/build/mac-host/dcrun --headless --content "$content" DCUSA$edition.cache > run.log 2>&1) \
        && echo "$1: $(cat $dir/container*/pipelines.txt 2>/dev/null | wc -l | tr -d ' ') new" \
        || echo "$1: failed, see $dir/run.log"
}
run attract 56000 & run daytona 44000 & run threeseven 44000 & run lakeside 44000 & wait
run canyon 44000 & run metro 44000 & run seaside 44000 & wait
touch $list
cat $list $work/*/container*/pipelines.txt | awk 'NF && !seen[$0]++' > $list.new && mv $list.new $list
echo "$list: $(wc -l < $list | tr -d ' ') pipelines"

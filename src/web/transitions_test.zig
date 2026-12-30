const std = @import("std");
const platform = @import("../platform.zig");
const Harness = @import("test.zig").Harness;

const log =
    \\<script>const log=[];for(const t of ['run','start','end','cancel'])document.addEventListener('transition'+t,e=>log.push(t+':'+(e.target.id||e.target.className)+':'+e.propertyName+':'+e.elapsedTime))</script>
;

test "a transition fires its events, which bubble" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ log ++
        \\<style>.on .x{transition:transform .03s cubic-bezier(.4,0,.2,1)}.a .x{transform:translateZ(0)}.b .x{transform:translate3d(-100%,0,0)}</style>
        \\<div id=s class="on a"><div id=x class=x></div></div>
    , 400, 300);
    try h.expect("var ended=0;s.addEventListener('transitionend',()=>ended++,{once:true});s.offsetWidth;s.className='on b';s.offsetWidth;log.join()", "");
    try h.waitFor("ended?'done':''");
    try h.expect("log.join()", "run:x:transform:0,start:x:transform:0,end:x:transform:0.03");
}

test "transitions are cancelled by other changes and by hiding" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ log ++
        \\<style>div{transition:opacity 60s,left 60s}</style><div id=x></div><div id=y></div><div id=z></div>
    , 400, 300);
    try h.expect("x.offsetWidth;x.style.opacity=y.style.opacity=z.style.opacity=.5;x.offsetWidth", "384");
    try h.settle();
    try h.expect("log.length", "6");
    try h.expect("log.length=0;x.style.opacity=1;y.style.display='none';z.remove();x.offsetWidth", "384");
    try h.settle();
    try h.expect("log.map(l=>l.split(':').slice(0,3).join(':')).sort().join()", "cancel:x:opacity,cancel:y:opacity,run:x:opacity,start:x:opacity");
}

test "no transition without a style to change from, or without values in between" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ log ++
        \\<style>.t{transition:all 1ms}.none{transition:none}</style>
        \\<div id=p style="display:none"><div id=x class=t></div></div><div id=y class=t></div><div id=z class=none></div>
    , 400, 300);
    try h.expect("getComputedStyle(x).opacity;p.style.display='block';x.style.opacity=0;y.style.width='10px';y.style.float='left';z.style.opacity=0;y.offsetWidth", "10");
    for (0..5) |_| {
        try h.settle();
        try platform.testing_io.sleep(.fromMilliseconds(2), .awake);
    }
    try h.expect("log.join()", "");
    try h.expect("y.style.width='20px';y.offsetWidth", "20");
    try h.waitFor("log.length===3?'done':''");
    try h.expect("log.join()", "run:y:width:0,start:y:width:0,end:y:width:0.001");
}

test "computed values of the transition properties" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html><div id=x style='transition:opacity .3s ease-in 50ms,margin-left 1s'></div><div id=y></div>", 400, 300);
    try h.expect("const c=getComputedStyle(x);[c.transitionProperty,c.transitionDuration,c.transitionDelay].join('|')", "opacity, margin-left|0.3s, 1s|0.05s, 0s");
    try h.expect("const d=getComputedStyle(y);[d.transitionProperty,d.transitionDuration,d.transitionDelay].join('|')", "all|0s|0s");
}

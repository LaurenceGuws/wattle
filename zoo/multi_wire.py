"""Verify one connection's actual DMA-BUF/syncobj lifetimes in a traced Zoo run."""
import collections
import re

APPS = ("wattle-multi-primary", "wattle-multi-occasional", "wattle-multi-idle")


def require(condition, description):
    if not condition:
        raise RuntimeError("multi wire: " + description)


def census(trace):
    # libwayland may recycle object IDs immediately after destruction.
    # Track live occurrences, not a global mapping from raw IDs to roles.
    surfaces = {}
    xdg = {}
    tops = {}
    syncs = {}
    managers = {}
    buffers = {}
    timelines = {}
    pairs = {}
    created = destroyed = timeline_created = timeline_destroyed = 0
    surface_created = surface_destroyed = 0
    sync_created = sync_destroyed = 0
    attaches = collections.Counter()
    commits = collections.Counter()
    role_occurrences = collections.Counter()
    pending_commit = set()

    def match(pattern, line):
        return re.search(pattern.replace("@", "[#@]"), line)

    for line in trace.splitlines():
        if " -> " not in line:
            continue
        m = match(r"wl_compositor@\d+\.create_surface\(new id wl_surface@(\d+)\)", line)
        if m:
            ident = int(m[1]); require(ident not in surfaces, "duplicate surface")
            surface_created += 1
            surfaces[ident] = {"occurrence":surface_created,"role":None}
        m = match(r"xdg_wm_base@\d+\.get_xdg_surface\(new id xdg_surface@(\d+), wl_surface@(\d+)\)", line)
        if m:
            ident, surf = map(int,m.groups())
            require(ident not in xdg and surf in surfaces,"exact XDG role")
            xdg[ident] = surf
        m = match(r"xdg_surface@(\d+)\.get_toplevel\(new id xdg_toplevel@(\d+)\)",line)
        if m:
            ident, top = map(int,m.groups())
            require(ident in xdg and top not in tops,"exact toplevel")
            tops[top] = xdg[ident]
        m = match(r'xdg_toplevel@(\d+)\.set_app_id\("([^"]+)"\)',line)
        if m:
            surf = surfaces[tops[int(m[1])]]
            require(m[2] in APPS and surf["role"] is None,"exact app ID")
            surf["role"] = m[2]
            role_occurrences[m[2]] += 1
        m = match(r"wp_linux_drm_syncobj_manager_v1@(\d+)\.get_surface\(new id wp_linux_drm_syncobj_surface_v1@(\d+), wl_surface@(\d+)\)",line)
        if m:
            manager, ident, surf = map(int,m.groups())
            require(ident not in syncs and manager not in managers and surf in surfaces,"exact sync surface")
            syncs[ident] = surf; managers[manager] = surf; sync_created += 1
        m = match(r"zwp_linux_buffer_params_v1@\d+\.create_immed\(new id wl_buffer@(\d+), (\d+), (\d+),",line)
        if m:
            ident,w,h = map(int,m.groups())
            require(ident not in buffers and w>0 and h>0,"live DMA-BUF occurrence")
            created += 1
            buffers[ident] = {"occurrence":created,"owner":None,"timeline":None}
        m = match(r"wp_linux_drm_syncobj_manager_v1@(\d+)\.import_timeline\(new id wp_linux_drm_syncobj_timeline_v1@(\d+),",line)
        if m:
            manager, ident = map(int,m.groups())
            require(manager in managers and ident not in timelines,"exact timeline import")
            timeline_created += 1
            timelines[ident] = {"occurrence":timeline_created,"owner":surfaces[managers[manager]]["occurrence"],"point":0,"buffer":None}
        m = match(r"wp_linux_drm_syncobj_surface_v1@(\d+)\.set_(acquire|release)_point\(wp_linux_drm_syncobj_timeline_v1@(\d+), (\d+), (\d+)\)",line)
        if m:
            surf = syncs[int(m[1])]
            occurrence = surfaces[surf]["occurrence"]
            timeline = int(m[3]); point = (int(m[4])<<32)|int(m[5])
            t = timelines[timeline]
            require(t["owner"]==occurrence and point>t["point"],"timeline ownership/monotonic point")
            t["point"]=point
            if m[2]=="acquire":
                require(surf not in pairs,"one acquire per pending commit")
                pairs[surf]=[timeline,point,None]
            else:
                require(surf in pairs and pairs[surf][0]==timeline and pairs[surf][2] is None and point>pairs[surf][1],"exact release pair")
                pairs[surf][2]=point
        m = match(r"wl_surface@(\d+)\.attach\(wl_buffer@(\d+),",line)
        if m:
            surf, ident = map(int,m.groups())
            require(surf in surfaces and ident in buffers and surf in pairs and pairs[surf][2] is not None and surf not in pending_commit,"live attachment and paired explicit sync")
            occurrence=surfaces[surf]["occurrence"]
            role=surfaces[surf]["role"]
            require(role in APPS,"known role")
            timeline=pairs.pop(surf)[0]; b=buffers[ident]; t=timelines[timeline]
            require(b["owner"] in (None,occurrence) and b["timeline"] in (None,t["occurrence"]) and t["buffer"] in (None,b["occurrence"]),"buffer/timeline cannot migrate to a different surface")
            b["owner"]=occurrence; b["timeline"]=t["occurrence"]; t["buffer"]=b["occurrence"]
            attaches[role]+=1;pending_commit.add(surf)
        m = match(r"wl_surface@(\d+)\.commit\(",line)
        if m:
            surf=int(m[1])
            if surf in pending_commit:
                pending_commit.remove(surf); commits[surfaces[surf]["role"]]+=1
        m = match(r"wl_buffer@(\d+)\.destroy\(",line)
        if m:
            ident=int(m[1]);require(ident in buffers,"exact buffer retirement")
            del buffers[ident];destroyed+=1
        m = match(r"wp_linux_drm_syncobj_timeline_v1@(\d+)\.destroy\(",line)
        if m:
            ident=int(m[1]);require(ident in timelines,"exact timeline retirement")
            del timelines[ident];timeline_destroyed+=1
        m = match(r"wp_linux_drm_syncobj_surface_v1@(\d+)\.destroy\(",line)
        if m:
            ident=int(m[1]);require(ident in syncs,"exact sync surface retirement")
            del syncs[ident];sync_destroyed+=1
        m = match(r"wp_linux_drm_syncobj_manager_v1@(\d+)\.destroy\(",line)
        if m:
            ident=int(m[1]);require(ident in managers,"exact sync manager retirement")
            del managers[ident]
        m = match(r"xdg_toplevel@(\d+)\.destroy\(",line)
        if m:
            del tops[int(m[1])]
        m = match(r"xdg_surface@(\d+)\.destroy\(",line)
        if m:
            del xdg[int(m[1])]
        m = match(r"wl_surface@(\d+)\.destroy\(",line)
        if m:
            surf=int(m[1]); require(surf in surfaces and surf not in pairs and surf not in pending_commit and surf not in syncs.values() and surf not in managers.values(),"exact role retirement")
            occurrence=surfaces[surf]["occurrence"]
            require(all(b["owner"]!=occurrence for b in buffers.values()) and all(t["owner"]!=occurrence for t in timelines.values()),"no live presentation resource for retired role")
            del surfaces[surf];surface_destroyed+=1
    expected=dict(zip(APPS,(242,35,2)))
    require(dict(attaches)==dict(commits)==expected,"per-role frame/commit census")
    require(dict(role_occurrences)==dict(zip(APPS,(1,2,1))),"recreated role occurrence")
    require(created==destroyed==timeline_created==timeline_destroyed==27,"complete image/timeline census")
    require(surface_created==surface_destroyed==sync_created==sync_destroyed==4,"complete surface census")
    require(not any((surfaces,xdg,tops,syncs,managers,buffers,timelines,pairs,pending_commit)),"all objects retired")
    return {"attaches":sum(attaches.values()),"by_role":dict(attaches),"role_occurrences":dict(role_occurrences),"creates":created,"destroys":destroyed,"timeline_created":timeline_created,"timeline_destroyed":timeline_destroyed,"surface_created":surface_created,"surface_destroyed":surface_destroyed}

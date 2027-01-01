# Captain's decisions

## 2026-11-28T13:15:28Z

> we need a strict 0 debt policy in wattle.

Recorded in AGENTS.md by commit `5a9f114` on 28 November 2026.

## Recorded 2026-11-28T20:45:55Z

> decision logs are mainly captain's words, and ummutable time stamped, we mostly got it wrong, I dont want to go to into depth, declaring somehting that is immutable 'active' is a bit silly

## Recorded 2026-11-28T21:20:25Z

> did we not say we want to own our own transport and keep libwayland as a second option?

> ok happy comrade, a conciderable amount of the fun is writing a lot of the scope ourselves, and assuring its efficient and debt free
>
> look at how the performance got slashed when we decided to own sdl's drawings.
>
> are we going to do a/b and see how far we can push it?

## Recorded 2026-11-29T17:05:08Z

> nonono I'd agree with you if I was aligned with wattle's scope.
> I like the broader scope, the rendering is 1 individually selectable module from the repo, 1 repo can have multiple gh tag streams from different artifacts of the same project right?

> We need to soon add waddle-integration(i think is waht we planmned to call it? or wattle-platform?) we need to migrate howl from sdl to wattle, because sdl's clipboard impl gave us a lot of issues in proving safety and correctness in howl

> we are missing valuble git checkpoint archeology if we implement literal full subsystems on the side comrade, yes lets move it into wattle's build, then we need to get our build and ops mature

## Recorded 2026-11-29T18:09:58Z

> now I want us to again, spend another round cleaning up builds, docs, and utils topologie so we dont stumble into rendering only scope thinking again, I absolutely hate when repo docs become walls of infinate duplicate and contradicting text sprinkled in randomly everywhere, you did good on your first round but we can  do much much better

## Recorded 2026-11-29T19:18:34Z

> ok we can put python on ice.
> lets bring vulkan forward, we were wating for a v2 to v3 protocol bump in snowman right?

## Recorded 2026-11-29T20:30:08Z

> oh we are supposed to be planning more backends? replace sdl does not mean only on linux(blushing emoji)

> yes we want a kickass zig gui module, do you think the world will hate us if we make another window boarder toolkit? idk why a boarderr turns into a toolkit? I'm a bit ignorant
>
> lets make a tui-zoo equivelant canary runtime for ourselves.
> 2 things I'd imagine is the quickest to get some demanding canaries is video payer widget, or we import a zig gaming module for some 2d scenes rendering?
> then we can do obscure poison tests, all of which ca nprobably stress all the wattle mods?

## Recorded 2026-11-29T21:03:50Z

> ok so 3 runtimes 1 utils module?
> the first should probably move to the rendering mod?

> ok aligned comrade lets make a cozy simulator environment for ourselves, we can read some of tigerbeetle(dev_references)'s style and actual sim ideology for a calibraion bar

## Recorded 2026-11-30T07:32:00Z

> ok perfect comrade, can we pragmatically bring sdl back just for benching against our backends? so vk can compete against its prev iteration and sdl until we beat sdl on our terms

## Recorded 2026-11-30T09:17:24Z

> ok well done comrade, and yes you can be rather quick with your actions wattle is still brand new, we can cahllenge early decisions and designs agressively while keeping the tigerstyle bars high

## Recorded 2026-11-30T09:54:05Z

> ok that sounds fine, well done.
> as long as we keep an eye out for when to retire vs promote workstream based src we can contniue

## Recorded 2026-11-30T09:59:29Z

> nonono you are being to cut throat, I did not mean stop persuing differrent techniques, I meant make sure we dont end up with 20 elaborate incompatible git trees.

## Recorded 2026-11-30T10:29:23Z

> ok happy comrade now lets go count the bits and the instructions, dogma up to the brim, I at least think we have the most explicit control we can have with boundries over to c, anyway, les abuse our environemnt and runtime as far as we can, patching std is not outlawed aswell

## Recorded 2026-11-30T12:50:26Z

> no I mean we are planning to replace sdl in howl app, it's clipboard friction with sdl api was the tipping point for creating wattle, our sdl replacement.
>
> IDK what the full scope of sdl is, so I'd not say 'if sdl does it we do it', I'd say 'what we need will be owned by wattle, and beating sdl on performance and overall efficiency is the qualifying gate'

> howl is not wattle's sole scope, we use wattle outside howl already in wayspot's shell layer gui work.
>
> wattle will be our zig based gui module, idk call it a tool kit or every time we discussed this domain before we could not really get a solid definition of scope vs project type idk how to word this even, long story short I want to own as much as we can in zig, allocate as much of the gui stack in our zig owned code, what's your thoughs for me?

> ok I like it comrade, but I dislike the word native, depending on context it can mean 10000 different things, when we interop in any language with an abi its native, if we call c from zig its native, when we have pure no dependency zig its native, everything qualifies as native

> ok I am aligned comrade.
> whats next for us?

## Recorded 2026-12-02

> ah yes we definately dont want to be immidiate mode ONLY
> what's your thoughts? how do we make this api pragmatic?
> facilitate howl own the retained pixels or just an opaque canvas object?

> I mean that sounds good comrade, I'm not the brightest graphics stack bolb so my opinions are far and few, lets give it a shot and let me know where to look and how it goes

## Rounded drawing before shared chrome (2 December 2026)

> yes so we'd probably need to make it a tight rounding design before tackling chrome that's one thing.

> well ok comrade we can do that and start!

The approved order is reusable rounded drawing, then shared bounded
editing and editable presentation, with Howl tab rename and Wayspot
search as independent consumers. Applications retain their draft
storage, focus, shortcuts, consent, actions, style and scheduling.
Do not make a mandatory widget tree or another text-shaping owner.

## Text ownership transfer (2 December 2026)

> comrade, I propose lifting text from howl, into wattle.
> but its a bit terminal shaped atm not general text boxy type api? I have no idea what these should look like optimally?

> ok aligned comrade lets do it!

Wattle Text succeeds Howl Text as the independent owner of font loading,
metrics, fallback, shaping, glyph rasterization and generated glyph production.
Move the existing engine first, preserve the low-level path and all proof/asset
provenance. Text and Render remain independent; UI composes them. General
text layout and Unicode boundary mechanics may grow in Text; UI owns editable
field presentation and interaction, not another shaping engine. Applications
retain storage, policy and scheduling. Remove the old Wattle vendor snapshot;
migrate Howl to the exact published dependency before retiring its source copy.

## Independent Unicode boundary owner (2 December 2026)

> ok we call it a sibling project, but hmm, then we need to ensure we dont pull in freetype/harfbuzz for a skinny vt build?

> happy with that, do we still have a comp time switch between a semantical and a draw-command output api?

> ok aligned comrade we can continue

Wattle Unicode is a pure Zig sibling of Text. Publish an independently
acquirable package; canonical VT must not acquire or configure font,
UI, drawing or window dependencies. Optional draw output is still selected
through the exact VT-owned module factory. Protect ASCII throughput and
reuse preclassified grapheme properties in terminal width lookup rather
than perform a second scalar lookup. One shared rule owner; terminal
width, presentation flags, retained-cluster eligibility and limits stay
with VT. Prove the migration before removing the prior machine.


## Vulkan dogfood and future renderer selection (4 December 2026)

> we can keep squeezing vulkan as hard as we can, but we can also add egl/gles/opengl idk which is relevant or the same thing. we can support metal(much later) and directxX(later but sooner than metal) etc etc. vulkan might be the best backend for howl on linux/x64? but it does not have to be our final destination, we can keep improving and adding backends

> ok happy comrade we can squeeze it.
> I'd also like to retire sdl from howl soon, so lets get a happy wattle path on vulkan so it can become the dogfood driver

Prioritize a qualified Vulkan path for Howl dogfood before adding a
competing renderer. Keep the reusable drawing contract independent of
backend algorithm and window transport. Window owns fractional density
and exact logical/physical geometry; Vulkan owns only its buffer
commit and execution. No implicit fallback or permanent Vulkan-only
scope. Future GLES/EGL, Direct3D and Metal remain separate qualification
choices, not prerequisites to the current cutover.


## Compositor output ownership and explicit executor lanes (6 December 2026)

> ok happy comrade, we also started gles I think? and egl? you can have a look , but we can get that raster path a reason to get off wlroot as a happy path

Retain CPU, Vulkan raster and Vulkan compute as distinct useful
execution capabilities. Compute remains the preferred qualified
high-throughput path, not a hardware portability prerequisite.
Raster is the first explicit independent compositor-output migration
lane; this does not select it permanently or authorize a hidden
fallback. Direct export, external image admission and synchronization
belong to Render, while scene policy, output demand, client release
obligations and display submission belong to their compositor/backend
owners. Retain GLES/EGL G5 as an independent experimental reference;
no parallel production-backend expansion selected by this decision.

## Premultiplied export ownership (19 December 2026)

> ok perfect comrade we can continue with premultiplied alpha exports in Wattle, lets reuse our existing export owner and preserve the opaque scanout contract, keep it pragmatic and idiomatic, let me know when you need me

## List geometry, not another widget (20 December 2026)

> maybe we can keep extendable primitives not the widget itself?

Retire the test-only concrete Menu. Keep row rectangles and visible range
calculation in UI; callers own painting, input, selection and actions.

- 2026-12-24 Captain: maintain one canonical Zig Wayland fork shared by Wattle and Snowman rather than independent vendored copies and individual versions. Pin the exact reviewed source in each consumer; preserve upstream lineage, Wattle transport changes, and lazy selection.

- 2026-12-30 Captain: “remember to read the style bible every now and then for bias re-calibration”.

- 2026-12-30 Captain: “ok we need it prestine comrade, do we keep the flag or not?” Keep one transfer capacity policy, with the caller's requested initial capacity expressing its allocation latency requirement.
- 2026-12-30 Captain requested “we need to get wattle's naming under control so we can make zig-audit's --name flag default”. He clarified “no need to rewrite external protocols, those cna get acks”. Use precise local names and acknowledge exact external format or protocol terminology at its declaration.

- 2026-12-31 Captain: “we must just tidy up fixtures so I dont keep questioning them make the naming explict”. Keep offline fixture authoring and foreign reference provenance explicit at the owning package.

- 2027-01-01 Captain: “are we doing the abi integgration correctly? should we not just eat a header?” Win32 uses the compiler-supplied SDK header via TranslateC, with declarations independent of C runtime linkage. Source editing and cross-builds on Home, actual Windows qualification on Dot.

# Image benchmark fixtures

Two real, opaque landscape photographs selected for wallpaper-scale
sampling and image-decoder qualification. They are test/benchmark assets,
not embedded production resources. No privately collected wallpaper or
unknown-license artwork belongs here. The opt-in root
`zig build bench -Doptimize=ReleaseFast -Dcpu=native -Dbench-workloads=wallpaper`
workload decodes these exact fixtures once outside the timed interval,
then measures native XRGB sampling and any explicitly supplied frozen reference.

Both photographs are by Bonnie Moreland and are published under
CC0-1.0. The complete legal text is in LICENSE-CC0.txt, obtained from
https://creativecommons.org/publicdomain/zero/1.0/legalcode.txt.
The photographs and their derivatives are not relicensed as Wattle MIT
source. Credit and provenance are retained even though attribution is not
required by CC0. No endorsement is implied.

## lake-mountain.jpg

- Title: Lake Mountain Landscape.
- Author: Bonnie Moreland.
- Publisher and explicit CC0 notice:
  https://isorepublic.com/photo/lake-mountain-landscape/
- Publisher reuse terms: https://isorepublic.com/license/
- Independent file and CC0 record:
  https://commons.wikimedia.org/wiki/File:Lake_Mountain_Landscape.jpg
- Download:
  https://upload.wikimedia.org/wikipedia/commons/7/75/Lake_Mountain_Landscape.jpg
- Original JPEG: 5184x3456, 2,915,869 bytes.
- Original SHA-1: 60eab74e7704db6375f1426fb11421ba29d7603e
  (matched the published Commons checksum).
- Original SHA-256:
  32c63883fbedbd2da1590245b1ccaa55bdb26ffa63bf3328456202356ed307d6
- Fixture: opaque sRGB JPEG, 3840x2560, 1,772,314 bytes.
- Preparation: ImageMagick 7.1.2-36 Q16-HDRI, offline.
  ```sh
  magick lake.jpg -auto-orient -colorspace sRGB -resize 3840x2560 \
    -strip -sampling-factor 4:4:4 -quality 90 lake-mountain.jpg
  ```
- Purpose: high-resolution downsampling, cover cropping, forest detail,
  water and smooth gradients.

## suttle-sunset.png

- Title: Sunset at Suttle Lake, Oregon (10 March 2017).
- Author: Bonnie Moreland.
- Author's source: https://www.flickr.com/photos/icetsarina/33387745695/
- File and CC0 record:
  https://commons.wikimedia.org/wiki/File:Sunset_at_Suttle_Lake,_Oregon_(33387745695).jpg
- Permanent reviewed record:
  https://commons.wikimedia.org/w/index.php?title=File:Sunset_at_Suttle_Lake,_Oregon_(33387745695).jpg&oldid=1017824258
- Commons FlickreviewR 2 recorded the Flickr CC0 license on 23 August 2021.
- Download:
  https://upload.wikimedia.org/wikipedia/commons/5/56/Sunset_at_Suttle_Lake%2C_Oregon_%2833387745695%29.jpg
- Original JPEG: 5184x3456, 13,804,575 bytes.
- Original SHA-256:
  7233b30cdf7f5b3c97a2868e63dbf4154fa9d17ea571f62eb5a4bb404ad2c8be
- Fixture: opaque 8-bit sRGB RGB PNG, 1920x1280, 4,176,744 bytes.
- Preparation: ImageMagick 7.1.2-36 Q16-HDRI, offline.
  ```sh
  magick suttle.jpg -auto-orient -colorspace sRGB -resize 1920x1280 \
    -strip -depth 8 -define png:color-type=2 \
    -define png:exclude-chunks=date,time PNG24:suttle-sunset.png
  ```
- Purpose: opaque PNG decoding, upsampling, cover cropping, fine branches
  and high-contrast edges. This is a PNG derivative of the source JPEG,
  not a claim that the original photograph was losslessly encoded.

Source and license records checked 2026-11-28. The checked-in files are
the authoritative frozen benchmark inputs; regenerating compressed files
with other encoder versions need not produce byte-identical results.
No ImageMagick dependency is introduced into Wattle's build or runtime.

Run `sha256sum -c SHA256SUMS` from this directory to verify exact fixture
and license bytes. Do not replace these fixtures without recording new
provenance, hashes and the resulting benchmark baseline change.

# Bookleaf

A native Mac app for turning photos of a book into a PDF. Requires macOS 13 or later.

## Download for Mac

Download [Bookleaf 1.7 for macOS](https://github.com/Coherence-Wizard/Bookleaf/releases/download/v1.7/Bookleaf-1.7-macOS.zip), expand the ZIP, and move Bookleaf to Applications. The release supports Apple silicon and Intel Macs running macOS 13 or later. It is signed locally and has no Apple notarization. You can also build it from the source below.

## Scan a Book

1. Open Bookleaf and choose **Choose Book Photos…**, or drop a folder or several images into the window. A folder import reads the image files directly inside it.
2. Bookleaf sorts by capture time. The first photo becomes the cover. Each subsequent photo produces two pages, left first. If an image lacks a capture time, Bookleaf tries its digitized time, image timestamp, and then its file dates. Ties use natural filename order. The time source appears below the selected photo.
3. Bookleaf applies the camera orientation and checks the reading direction of the text before finding the spine and page corners. For an illustrated spread with little readable text, it estimates the spine direction and flags the photo for review. **Rotate Left** or **Rotate Right** turns the selected photo and redetects its corners. This resets any hand-adjusted corners on that photo.
4. Select a photo in the sidebar. In **Crop**, drag the colored handles to adjust any corner. Both pages share one spine. Check **Include Rounded Tops and Bottoms** to fit both bowed edges. Uncheck it to restore the previous crop. The checkbox starts off. **Apply to All Spreads** copies the setting throughout the book. Drag either white handle to move the top or bottom of the spine on both pages together. A viewfinder beside a photo indicates an uncertain crop.
5. Select **Page Preview** to see the processed page. **Clean Paper** compensates for shadows and mild color casts. **Grayscale** removes color. **Original Color** keeps the photographed colors and is the default for the cover. For a mildly blurry photo, check **Sharpen** to increase contrast along the writing. The finish and sharpening apply to both pages of the selected spread. Use **Apply to All Spreads** beside **Sharpen** to copy its on or off setting throughout the book. The cover has its own sharpening setting.
6. Choose **Export PDF** and a destination. Export uses the current corners and finishes. You can open the completed PDF or reveal it in Finder.

All processing runs on your Mac. Keep the source photos available through export. Edits are held in the current window. Starting another import or quitting discards those adjustments. The output is an image-based PDF. Four-corner perspective correction handles angled shots. A tight binding can still leave curved text near the gutter.

## Build

Double-click **build.command**, or run it from Terminal. With Apple's Command Line Tools installed, it compiles both Apple silicon and Intel slices, bundles the icon, and locally signs the app. The default output is `build/Bookleaf.app` in this source folder. An optional argument specifies a different output bundle.

The app uses SwiftUI, Vision, Image I/O, Core Image, and Core Graphics. PDF export processes one photo at a time, using up to 6,000 pixels on the long side of the source photo. Each page keeps its corrected aspect ratio and is placed at 300 pixels per inch.

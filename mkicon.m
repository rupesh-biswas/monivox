// Draws the Monivox app icon to a 1024px PNG: a monitor with sound waves on its screen.
// Usage: mkicon out.png   (install.sh turns it into AppIcon.icns)
#import <AppKit/AppKit.h>

static NSImage *symbol(NSString *name, CGFloat points, NSColor *color) {
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration configurationWithPointSize:points weight:NSFontWeightSemibold];
    NSImageSymbolConfiguration *palette = [NSImageSymbolConfiguration configurationWithPaletteColors:@[color]];
    config = [config configurationByApplyingConfiguration:palette];
    return [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil] imageWithSymbolConfiguration:config];
}

static void draw_centered(NSImage *image, CGFloat center_x, CGFloat center_y) {
    NSSize size = image.size;
    [image drawInRect:NSMakeRect(center_x - size.width / 2, center_y - size.height / 2, size.width, size.height)];
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: mkicon out.png\n");
        return 1;
    }
    int size = 1024;
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:size pixelsHigh:size
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];

    // Apple icon grid: 824px rounded square centred in 1024
    NSRect tile = NSMakeRect(100, 100, 824, 824);
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:tile xRadius:185 yRadius:185];
    NSGradient *fill = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithSRGBRed:0.20 green:0.62 blue:0.98 alpha:1]
                                                     endingColor:[NSColor colorWithSRGBRed:0.24 green:0.20 blue:0.78 alpha:1]];
    [fill drawInBezierPath:shape angle:-60];

    NSColor *white = NSColor.whiteColor;
    NSImage *monitor = symbol(@"display", 470, white);
    draw_centered(monitor, 512, 512);

    // the screen area sits in the upper part of the display symbol
    NSColor *ink = [NSColor colorWithSRGBRed:0.22 green:0.30 blue:0.86 alpha:1];
    NSImage *waves = symbol(@"speaker.wave.2.fill", 170, ink);
    draw_centered(waves, 512, 556);

    [NSGraphicsContext restoreGraphicsState];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
}

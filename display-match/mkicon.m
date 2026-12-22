// Draws the Display Match icon to a 1024px PNG: one sun shared by two panels.
// Usage: mkicon out.png   (install.sh turns it into AppIcon.icns)
#import <AppKit/AppKit.h>

static NSColor *rgb(CGFloat red, CGFloat green, CGFloat blue) {
    return [NSColor colorWithSRGBRed:red green:green blue:blue alpha:1];
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: mkicon out.png\n");
        return 1;
    }
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:1024 pixelsHigh:1024
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];

    // Apple icon grid: 824px rounded square centred in 1024.
    NSBezierPath *tile = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100, 100, 824, 824) xRadius:185 yRadius:185];
    NSGradient *dusk = [[NSGradient alloc] initWithStartingColor:rgb(0.29, 0.36, 0.78) endingColor:rgb(0.09, 0.11, 0.30)];
    [dusk drawInBezierPath:tile angle:-90];

    NSBezierPath *panels = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(212, 292, 284, 440) xRadius:52 yRadius:52];
    [panels appendBezierPathWithRoundedRect:NSMakeRect(528, 292, 284, 440) xRadius:52 yRadius:52];
    [rgb(1.00, 0.96, 0.88) setFill];
    [panels fill];

    [panels addClip];
    NSBezierPath *sun = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(352, 352, 320, 320)];
    NSGradient *glow = [[NSGradient alloc] initWithStartingColor:rgb(1.00, 0.78, 0.25) endingColor:rgb(0.98, 0.55, 0.18)];
    [glow drawInBezierPath:sun angle:-90];

    [NSGraphicsContext restoreGraphicsState];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
}

// Draws the app icon to a 1024px PNG: two screens filled to the same level, by one wave.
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

    NSBezierPath *stands = [NSBezierPath bezierPath];
    NSBezierPath *panels = [NSBezierPath bezierPath];
    for (NSNumber *left in @[@178, @530]) {
        CGFloat x = left.doubleValue;
        [stands appendBezierPathWithRect:NSMakeRect(x + 130, 366, 56, 80)];
        [stands appendBezierPathWithRoundedRect:NSMakeRect(x + 78, 340, 160, 32) xRadius:16 yRadius:16];
        [panels appendBezierPathWithRoundedRect:NSMakeRect(x, 430, 316, 254) xRadius:40 yRadius:40];
    }
    [rgb(0.72, 0.77, 0.95) setFill];
    [stands fill];
    [rgb(0.96, 0.97, 1.00) setFill];
    [panels fill];

    [panels addClip];
    NSBezierPath *wave = [NSBezierPath bezierPath];
    [wave moveToPoint:NSMakePoint(178, 430)];
    for (CGFloat x = 178; x <= 846; x += 4) {
        [wave lineToPoint:NSMakePoint(x, 556 + 40 * sin((x - 178) / 668 * 4 * M_PI))];
    }
    [wave lineToPoint:NSMakePoint(846, 430)];
    [wave closePath];
    NSGradient *glow = [[NSGradient alloc] initWithStartingColor:rgb(1.00, 0.74, 0.30) endingColor:rgb(0.97, 0.45, 0.33)];
    [glow drawInBezierPath:wave angle:-90];

    [NSGraphicsContext restoreGraphicsState];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
}

// Draws the app icon: a monitor in the place of the loudspeaker in the volume symbol.
// Usage: mkicon AppIcon.iconset   (install.sh turns the folder into AppIcon.icns)
#import <AppKit/AppKit.h>

static NSColor *rgb(CGFloat red, CGFloat green, CGFloat blue) {
    return [NSColor colorWithSRGBRed:red green:green blue:blue alpha:1];
}

static NSBezierPath *rounded(CGFloat x, CGFloat y, CGFloat width, CGFloat height, CGFloat radius) {
    return [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, y, width, height) xRadius:radius yRadius:radius];
}

static void fade(NSBezierPath *shape, NSColor *top, NSColor *bottom) {
    [[[NSGradient alloc] initWithStartingColor:top endingColor:bottom] drawInBezierPath:shape angle:-90];
}

// On a canvas of 1024 x 1024.
static void draw_icon(void) {
    // Apple's icon grid. macOS cuts the corners to its own shape and adds a glass edge.
    fade(rounded(100, 100, 824, 824, 185), rgb(0.36, 0.43, 0.95), rgb(0.11, 0.13, 0.41));

    [rgb(0.73, 0.77, 1.00) setFill];
    [[NSBezierPath bezierPathWithRect:NSMakeRect(370, 332, 80, 80)] fill];
    [rounded(312, 308, 196, 40, 20) fill];
    [rgb(1, 1, 1) set];
    [rounded(184, 398, 452, 336, 70) fill];
    fade(rounded(228, 442, 364, 248, 46), rgb(1.00, 0.75, 0.23), rgb(0.95, 0.29, 0.36));

    for (NSNumber *radius in @[@142, @240]) {
        NSBezierPath *wave = [NSBezierPath bezierPath];
        [wave appendBezierPathWithArcWithCenter:NSMakePoint(582, 566) radius:radius.doubleValue startAngle:-42 endAngle:42];
        wave.lineWidth = 52;
        wave.lineCapStyle = NSLineCapStyleRound;
        [wave stroke];
    }
}

static BOOL write_icon(NSString *path, int pixels) {
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:pixels pixelsHigh:pixels
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
    CGContextScaleCTM(NSGraphicsContext.currentContext.CGContext, pixels / 1024.0, pixels / 1024.0);
    draw_icon();
    [NSGraphicsContext restoreGraphicsState];
    return [[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: mkicon AppIcon.iconset\n");
        return 1;
    }
    BOOL ok = YES;
    // No pictures of 16 and 32 pixels: macOS puts those on a gray plate, but shrinks the larger ones itself.
    for (NSNumber *size in @[@32, @128, @256, @512]) {
        for (int scale = size.intValue == 32 ? 2 : 1; scale <= 2; scale++) {
            NSString *name = [NSString stringWithFormat:@"%s/icon_%@x%@%@.png", argv[1], size, size, scale == 2 ? @"@2x" : @""];
            ok = write_icon(name, size.intValue * scale) && ok;
        }
    }
    return ok ? 0 : 1;
}

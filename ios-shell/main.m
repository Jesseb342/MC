#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <QuartzCore/CADisplayLink.h>
#import <AVFoundation/AVFoundation.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "libretro.h"

static uint32_t g_framebuf[256 * 240];
static enum retro_pixel_format g_pixfmt = RETRO_PIXEL_FORMAT_XRGB8888;
static uint32_t g_touch_mask = 0;

#define AUDIO_RING_FRAMES 32768
#define AUDIO_PREFILL_FRAMES 2048
static int16_t g_audio_ring[AUDIO_RING_FRAMES * 2];
static size_t g_audio_r = 0;
static size_t g_audio_w = 0;
static size_t g_audio_count = 0;
static double g_audio_frac = 0.0;
static double g_core_sample_rate = 44100.0;
static double g_hw_sample_rate = 44100.0;
static BOOL g_audio_primed = NO;
static BOOL g_game_loaded = NO;
static pthread_mutex_t g_audio_lock = PTHREAD_MUTEX_INITIALIZER;

static void audio_reset_buffer(void) {
    pthread_mutex_lock(&g_audio_lock);
    g_audio_r = 0;
    g_audio_w = 0;
    g_audio_count = 0;
    g_audio_frac = 0.0;
    g_audio_primed = NO;
    pthread_mutex_unlock(&g_audio_lock);
}

static void audio_push_stereo(int16_t left, int16_t right) {
    pthread_mutex_lock(&g_audio_lock);
    if (g_audio_count >= AUDIO_RING_FRAMES) {
        g_audio_r = (g_audio_r + 1) % AUDIO_RING_FRAMES;
        g_audio_count--;
    }
    g_audio_ring[g_audio_w * 2] = left;
    g_audio_ring[g_audio_w * 2 + 1] = right;
    g_audio_w = (g_audio_w + 1) % AUDIO_RING_FRAMES;
    g_audio_count++;
    if (g_audio_count >= AUDIO_PREFILL_FRAMES) {
        g_audio_primed = YES;
    }
    pthread_mutex_unlock(&g_audio_lock);
}

static void cb_video_refresh(const void *data, unsigned width, unsigned height, size_t pitch) {
    if (!data || width == 0 || height == 0) return;
    const uint8_t *src = (const uint8_t *)data;
    for (unsigned y = 0; y < height && y < 240; y++) {
        const uint8_t *row = src + y * pitch;
        for (unsigned x = 0; x < width && x < 256; x++) {
            uint32_t px = 0xFF000000u;
            if (g_pixfmt == RETRO_PIXEL_FORMAT_XRGB8888) {
                uint32_t v = ((const uint32_t *)row)[x];
                px = 0xFF000000u | (v & 0x00FFFFFFu);
            } else if (g_pixfmt == RETRO_PIXEL_FORMAT_RGB565) {
                uint16_t v = ((const uint16_t *)row)[x];
                uint8_t r = (uint8_t)(((v >> 11) & 0x1F) * 255 / 31);
                uint8_t g = (uint8_t)(((v >> 5) & 0x3F) * 255 / 63);
                uint8_t b = (uint8_t)((v & 0x1F) * 255 / 31);
                px = 0xFF000000u | ((uint32_t)r << 16) | ((uint32_t)g << 8) | b;
            } else {
                uint16_t v = ((const uint16_t *)row)[x];
                uint8_t r = (uint8_t)(((v >> 10) & 0x1F) * 255 / 31);
                uint8_t g = (uint8_t)(((v >> 5) & 0x1F) * 255 / 31);
                uint8_t b = (uint8_t)((v & 0x1F) * 255 / 31);
                px = 0xFF000000u | ((uint32_t)r << 16) | ((uint32_t)g << 8) | b;
            }
            g_framebuf[y * 256 + x] = px;
        }
    }
}

static void cb_audio_sample(int16_t left, int16_t right) {
    audio_push_stereo(left, right);
}

static size_t cb_audio_sample_batch(const int16_t *data, size_t frames) {
    if (!data || frames == 0) return 0;
    for (size_t i = 0; i < frames; i++) {
        audio_push_stereo(data[i * 2], data[i * 2 + 1]);
    }
    return frames;
}

static void cb_input_poll(void) {}

static int16_t cb_input_state(unsigned port, unsigned device, unsigned index, unsigned id) {
    (void)index;
    if (port != 0 || device != RETRO_DEVICE_JOYPAD) return 0;

    int16_t pressed = (g_touch_mask & (1u << id)) ? 1 : 0;

    GCController *ctl = GCController.controllers.firstObject;
    GCExtendedGamepad *gp = ctl.extendedGamepad;
    if (gp) {
        if (id == RETRO_DEVICE_ID_JOYPAD_UP && (gp.dpad.up.isPressed || gp.leftThumbstick.up.isPressed)) pressed = 1;
        if (id == RETRO_DEVICE_ID_JOYPAD_DOWN && (gp.dpad.down.isPressed || gp.leftThumbstick.down.isPressed)) pressed = 1;
        if (id == RETRO_DEVICE_ID_JOYPAD_LEFT && (gp.dpad.left.isPressed || gp.leftThumbstick.left.isPressed)) pressed = 1;
        if (id == RETRO_DEVICE_ID_JOYPAD_RIGHT && (gp.dpad.right.isPressed || gp.leftThumbstick.right.isPressed)) pressed = 1;
        if (id == RETRO_DEVICE_ID_JOYPAD_B && (gp.buttonA.isPressed || gp.buttonX.isPressed)) pressed = 1;
        if (id == RETRO_DEVICE_ID_JOYPAD_A && (gp.buttonB.isPressed || gp.buttonY.isPressed)) pressed = 1;
        if (id == RETRO_DEVICE_ID_JOYPAD_SELECT && gp.buttonOptions.isPressed) pressed = 1;
        if (id == RETRO_DEVICE_ID_JOYPAD_START && gp.buttonMenu.isPressed) pressed = 1;
    }
    return pressed;
}

static bool cb_environment(unsigned cmd, void *data) {
    switch (cmd) {
        case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: {
            const enum retro_pixel_format *fmt = (const enum retro_pixel_format *)data;
            if (!fmt) return false;
            if (*fmt == RETRO_PIXEL_FORMAT_XRGB8888 ||
                *fmt == RETRO_PIXEL_FORMAT_RGB565 ||
                *fmt == RETRO_PIXEL_FORMAT_0RGB1555) {
                g_pixfmt = *fmt;
                return true;
            }
            return false;
        }
        case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
        case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY: {
            const char **dir = (const char **)data;
            if (dir) *dir = NSTemporaryDirectory().UTF8String;
            return true;
        }
        default:
            return false;
    }
}

@interface EmulatorVC : UIViewController
@property (nonatomic, strong) UIImageView *screenView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, strong) AVAudioEngine *audioEngine;
@property (nonatomic, strong) AVAudioSourceNode *sourceNode;
@end

@implementation EmulatorVC

- (NSString *)documentsDirectory {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return paths.firstObject ?: NSTemporaryDirectory();
}

- (NSArray<NSString *> *)availableROMPaths {
    NSString *docsDir = [self documentsDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:docsDir error:nil];
    NSMutableArray<NSString *> *roms = [NSMutableArray array];

    for (NSString *name in entries) {
        if ([[name.pathExtension lowercaseString] isEqualToString:@"nes"]) {
            [roms addObject:[docsDir stringByAppendingPathComponent:name]];
        }
    }

    [roms sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [a.lastPathComponent localizedCaseInsensitiveCompare:b.lastPathComponent];
    }];
    return roms;
}

- (BOOL)loadROMAtPath:(NSString *)romPath {
    NSData *romData = romPath ? [NSData dataWithContentsOfFile:romPath] : nil;
    if (romData.length == 0) return NO;

    if (g_game_loaded) {
        retro_unload_game();
        g_game_loaded = NO;
    }
    audio_reset_buffer();
    memset(g_framebuf, 0, sizeof(g_framebuf));

    struct retro_game_info info = {0};
    info.path = romPath.UTF8String;
    info.data = romData.bytes;
    info.size = romData.length;

    if (!retro_load_game(&info)) {
        self.statusLabel.text = [NSString stringWithFormat:@"Failed: %@", romPath.lastPathComponent];
        return NO;
    }

    g_game_loaded = YES;
    struct retro_system_av_info av_info = {0};
    retro_get_system_av_info(&av_info);
    if (av_info.timing.sample_rate > 8000.0) {
        g_core_sample_rate = av_info.timing.sample_rate;
    }

    self.statusLabel.text = romPath.lastPathComponent;
    return YES;
}

- (void)presentROMPicker {
    NSArray<NSString *> *roms = [self availableROMPaths];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Select NES ROM"
                                                                  message:@"Drop .nes files into the app's Documents folder via Files."
                                                           preferredStyle:UIAlertControllerStyleActionSheet];

    if (roms.count == 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"No .nes files found in Documents"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
    } else {
        for (NSString *path in roms) {
            [sheet addAction:[UIAlertAction actionWithTitle:path.lastPathComponent
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(__unused UIAlertAction *action) {
                [self loadROMAtPath:path];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    }

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width - 96, 52, 80, 32);
    }

    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)setupAudio {
    NSError *err = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback error:&err];
    [session setPreferredSampleRate:48000.0 error:&err];
    [session setPreferredIOBufferDuration:0.015 error:&err];
    [session setActive:YES error:&err];

    self.audioEngine = [[AVAudioEngine alloc] init];
    double outRate = [self.audioEngine.mainMixerNode outputFormatForBus:0].sampleRate;
    if (outRate < 8000.0) outRate = session.sampleRate > 0 ? session.sampleRate : 48000.0;
    g_hw_sample_rate = outRate;

    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:g_hw_sample_rate channels:2];

    self.sourceNode = [[AVAudioSourceNode alloc] initWithFormat:format renderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp, AVAudioFrameCount frameCount, AudioBufferList *outputData) {
        (void)timestamp;
        float *leftOut = (float *)outputData->mBuffers[0].mData;
        float *rightOut = (outputData->mNumberBuffers > 1) ? (float *)outputData->mBuffers[1].mData : leftOut;

        if (pthread_mutex_trylock(&g_audio_lock) != 0) {
            for (AVAudioFrameCount i = 0; i < frameCount; i++) {
                if (outputData->mNumberBuffers == 1) {
                    leftOut[i * 2] = 0.0f;
                    leftOut[i * 2 + 1] = 0.0f;
                } else {
                    leftOut[i] = 0.0f;
                    rightOut[i] = 0.0f;
                }
            }
            if (isSilence) *isSilence = YES;
            return noErr;
        }

        double step = (g_core_sample_rate > 0.0 && g_hw_sample_rate > 0.0)
            ? (g_core_sample_rate / g_hw_sample_rate)
            : 1.0;

        if (g_audio_count > AUDIO_PREFILL_FRAMES * 2) step *= 1.015;
        else if (g_audio_count < AUDIO_PREFILL_FRAMES / 2) step *= 0.985;

        for (AVAudioFrameCount i = 0; i < frameCount; i++) {
            float lf = 0.0f;
            float rf = 0.0f;
            if (g_audio_primed && g_audio_count >= 2) {
                size_t idx0 = g_audio_r;
                size_t idx1 = (g_audio_r + 1) % AUDIO_RING_FRAMES;
                float l0 = (float)g_audio_ring[idx0 * 2] / 32768.0f;
                float r0 = (float)g_audio_ring[idx0 * 2 + 1] / 32768.0f;
                float l1 = (float)g_audio_ring[idx1 * 2] / 32768.0f;
                float r1 = (float)g_audio_ring[idx1 * 2 + 1] / 32768.0f;
                float frac = (float)g_audio_frac;
                lf = l0 + (l1 - l0) * frac;
                rf = r0 + (r1 - r0) * frac;

                g_audio_frac += step;
                while (g_audio_frac >= 1.0 && g_audio_count > 1) {
                    g_audio_frac -= 1.0;
                    g_audio_r = (g_audio_r + 1) % AUDIO_RING_FRAMES;
                    g_audio_count--;
                }
            } else if (g_audio_count == 0) {
                g_audio_primed = NO;
            }

            if (outputData->mNumberBuffers == 1) {
                leftOut[i * 2] = lf;
                leftOut[i * 2 + 1] = rf;
            } else {
                leftOut[i] = lf;
                rightOut[i] = rf;
            }
        }

        pthread_mutex_unlock(&g_audio_lock);
        if (isSilence) *isSilence = NO;
        return noErr;
    }];

    [self.audioEngine attachNode:self.sourceNode];
    [self.audioEngine connect:self.sourceNode to:self.audioEngine.mainMixerNode format:format];
    [self.audioEngine startAndReturnError:&err];
}

- (UIButton *)makeBtn:(NSString *)title frame:(CGRect)rect retroId:(unsigned)retroId {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.frame = rect;
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    btn.backgroundColor = [[UIColor darkGrayColor] colorWithAlphaComponent:0.75];
    btn.layer.cornerRadius = 8.0;
    btn.tag = (NSInteger)retroId;
    [btn addTarget:self action:@selector(btnDown:) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(btnUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self.view addSubview:btn];
    return btn;
}

- (void)btnDown:(UIButton *)sender { g_touch_mask |= (1u << (unsigned)sender.tag); }
- (void)btnUp:(UIButton *)sender { g_touch_mask &= ~(1u << (unsigned)sender.tag); }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

    CGFloat w = self.view.bounds.size.width;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 48, w - 116, 28)];
    self.statusLabel.textColor = [UIColor lightGrayColor];
    self.statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.statusLabel.text = @"Drop .nes files into Documents";
    [self.view addSubview:self.statusLabel];

    UIButton *romBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    romBtn.frame = CGRectMake(w - 92, 46, 76, 32);
    [romBtn setTitle:@"ROM" forState:UIControlStateNormal];
    [romBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    romBtn.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.85];
    romBtn.layer.cornerRadius = 8.0;
    [romBtn addTarget:self action:@selector(presentROMPicker) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:romBtn];

    CGFloat screenTop = 86;
    CGFloat screenH = w * (240.0 / 256.0);
    self.screenView = [[UIImageView alloc] initWithFrame:CGRectMake(0, screenTop, w, screenH)];
    self.screenView.contentMode = UIViewContentModeScaleAspectFit;
    self.screenView.layer.magnificationFilter = kCAFilterNearest;
    [self.view addSubview:self.screenView];

    CGFloat padY = screenTop + screenH + 32;
    [self makeBtn:@"◀" frame:CGRectMake(24, padY + 44, 52, 52) retroId:RETRO_DEVICE_ID_JOYPAD_LEFT];
    [self makeBtn:@"▶" frame:CGRectMake(128, padY + 44, 52, 52) retroId:RETRO_DEVICE_ID_JOYPAD_RIGHT];
    [self makeBtn:@"▲" frame:CGRectMake(76, padY, 52, 52) retroId:RETRO_DEVICE_ID_JOYPAD_UP];
    [self makeBtn:@"▼" frame:CGRectMake(76, padY + 88, 52, 52) retroId:RETRO_DEVICE_ID_JOYPAD_DOWN];

    [self makeBtn:@"B" frame:CGRectMake(w - 148, padY + 40, 58, 58) retroId:RETRO_DEVICE_ID_JOYPAD_B];
    [self makeBtn:@"A" frame:CGRectMake(w - 82, padY + 12, 58, 58) retroId:RETRO_DEVICE_ID_JOYPAD_A];

    [self makeBtn:@"SEL" frame:CGRectMake(w * 0.5 - 74, padY + 140, 64, 34) retroId:RETRO_DEVICE_ID_JOYPAD_SELECT];
    [self makeBtn:@"START" frame:CGRectMake(w * 0.5 + 10, padY + 140, 64, 34) retroId:RETRO_DEVICE_ID_JOYPAD_START];

    retro_set_environment(cb_environment);
    retro_set_video_refresh(cb_video_refresh);
    retro_set_audio_sample(cb_audio_sample);
    retro_set_audio_sample_batch(cb_audio_sample_batch);
    retro_set_input_poll(cb_input_poll);
    retro_set_input_state(cb_input_state);
    retro_init();

    NSArray<NSString *> *roms = [self availableROMPaths];
    NSString *initialROM = roms.firstObject;
    if (!initialROM) {
        initialROM = [[NSBundle mainBundle] pathForResource:@"game" ofType:@"nes"];
    }
    if (initialROM) {
        [self loadROMAtPath:initialROM];
    }

    [self setupAudio];

    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    self.displayLink.preferredFramesPerSecond = 60;
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)tick {
    if (!g_game_loaded) return;
    retro_run();

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        g_framebuf, 256, 240, 8, 256 * 4, cs,
        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little
    );
    if (ctx) {
        CGImageRef cgImg = CGBitmapContextCreateImage(ctx);
        if (cgImg) {
            self.screenView.image = [UIImage imageWithCGImage:cgImg];
            CGImageRelease(cgImg);
        }
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application; (void)launchOptions;
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[EmulatorVC alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}

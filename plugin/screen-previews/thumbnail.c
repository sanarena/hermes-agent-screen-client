// Preserve native text detail on typical desktops. Larger displays are
// reduced inside Xvnc. Only a bounded, compressed snapshot crosses the LAN.
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/Xrender.h>
#include <gdk-pixbuf/gdk-pixbuf.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(void) {
    alarm(4);
    Display *d = XOpenDisplay(NULL);
    if (!d) return 1;
    int s = DefaultScreen(d);
    Window root = RootWindow(d, s);
    int w = DisplayWidth(d, s), h = DisplayHeight(d, s);
    if (w <= 0 || h <= 0 || w > 16384 || h > 16384) return 2;
    double factor = MIN(1., MIN(1440. / w, 960. / h));
    int tw = MAX(1, (int)(factor * w + .5)), th = MAX(1, (int)(factor * h + .5));
    XRenderPictFormat *visual = XRenderFindVisualFormat(d, DefaultVisual(d, s));
    XRenderPictFormat *rgb = XRenderFindStandardFormat(d, PictStandardRGB24);
    if (!visual || !rgb) return 3;
    XImage *image;
    if (w == tw && h == th && visual->id == rgb->id) {
        image = XGetImage(d, root, 0, 0, w, h, AllPlanes, ZPixmap);
    } else {
        XRenderPictureAttributes opts = {.subwindow_mode = IncludeInferiors};
        Picture source = XRenderCreatePicture(d, root, visual, CPSubwindowMode, &opts);
        Pixmap small = XCreatePixmap(d, root, tw, th, 24);
        Picture target = XRenderCreatePicture(d, small, rgb, 0, NULL);
        XTransform scale = {{{XDoubleToFixed((double)w/tw),0,0},
                             {0,XDoubleToFixed((double)h/th),0},
                             {0,0,XDoubleToFixed(1)}}};
        XRenderSetPictureTransform(d, source, &scale);
        XRenderSetPictureFilter(d, source, FilterBilinear, NULL, 0);
        XRenderComposite(d, PictOpSrc, source, None, target, 0,0,0,0,0,0,tw,th);
        image = XGetImage(d, small, 0, 0, tw, th, AllPlanes, ZPixmap);
    }
    XCloseDisplay(d);
    if (!image) return 4;
    GdkPixbuf *buf = gdk_pixbuf_new(GDK_COLORSPACE_RGB, FALSE, 8, tw, th);
    if (!buf) return 5;
    for (int y=0; y<th; y++) {
        unsigned char *p = gdk_pixbuf_get_pixels(buf) + y*gdk_pixbuf_get_rowstride(buf);
        if (image->bits_per_pixel == 32 && image->byte_order == LSBFirst) {
            const unsigned char *src = (unsigned char *)image->data + y * image->bytes_per_line;
            for (int x=0; x<tw; x++, src+=4) {
                *p++=src[2]; *p++=src[1]; *p++=src[0];
            }
            continue;
        }
        for (int x=0; x<tw; x++) {
            unsigned long pixel = XGetPixel(image,x,y);
            *p++ = pixel >> 16;
            *p++ = pixel >> 8;
            *p++ = pixel;
        }
    }
    XDestroyImage(image);
    gchar *bytes = NULL;
    gsize length = 0;
    // Keep fine text crisp. Dense photos or noisy video must still fit
    // within the existing API payload limit, including on older clients.
    const char *qualities[] = {"90", "76", "58", "40"};
    for (unsigned i=0; i<G_N_ELEMENTS(qualities); i++) {
        if (i == 2) {
            GdkPixbuf *scaled = gdk_pixbuf_scale_simple(buf, MAX(1,tw*2/3),
                MAX(1,th*2/3), GDK_INTERP_BILINEAR);
            g_object_unref(buf);
            if (!scaled) return 6;
            buf = scaled;
        }
        if (!gdk_pixbuf_save_to_buffer(buf, &bytes, &length, "jpeg", NULL,
                                      "quality", qualities[i], NULL))
            return 6;
        if (length <= 262144) break;
        g_free(bytes);
        bytes = NULL;
    }
    if (!bytes) return 6;
    int success = fwrite(bytes, 1, length, stdout) == length;
    g_free(bytes);
    g_object_unref(buf);
    return success ? 0 : 7;
}

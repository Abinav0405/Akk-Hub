package sg.akk.hub;

import android.Manifest;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.drawable.Drawable;
import android.util.Log;
import android.util.Size;
import android.view.Surface;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.WebView;
import androidx.annotation.NonNull;
import androidx.camera.core.Camera;
import androidx.camera.core.CameraSelector;
import androidx.camera.core.ImageCapture;
import androidx.camera.core.ImageCaptureException;
import androidx.camera.core.ImageProxy;
import androidx.camera.core.Preview;
import androidx.camera.core.ZoomState;
import androidx.camera.core.resolutionselector.AspectRatioStrategy;
import androidx.camera.core.resolutionselector.ResolutionSelector;
import androidx.camera.core.resolutionselector.ResolutionStrategy;
import androidx.camera.lifecycle.ProcessCameraProvider;
import androidx.camera.view.PreviewView;
import androidx.core.content.ContextCompat;
import androidx.lifecycle.LifecycleOwner;
import com.getcapacitor.JSObject;
import com.getcapacitor.PermissionState;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;
import com.getcapacitor.annotation.Permission;
import com.getcapacitor.annotation.PermissionCallback;
import com.google.common.util.concurrent.ListenableFuture;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.nio.ByteBuffer;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Site-photo viewfinder drawn by CameraX straight from the camera hardware.
 *
 * Android WebView getUserMedia hands back a cropped, landscape feed on many phones,
 * so the Hub's "1×" looked about 2× zoomed in. This plugin opens the real camera at
 * its full 4:3 sensor area (same as the phone's own camera app), puts the live
 * picture in a PreviewView directly behind the WebView at the rectangle the page
 * asks for, and takes full-field stills. The page makes that rectangle transparent.
 */
@CapacitorPlugin(
    name = "HubCamera",
    permissions = { @Permission(strings = { Manifest.permission.CAMERA }, alias = "camera") }
)
public class HubCameraPlugin extends Plugin {

    private static final String TAG = "HubCamera";
    private static final int STILL_MAX_LONG_EDGE = 2560;
    private static final int STILL_JPEG_QUALITY = 92;

    private PreviewView previewView;
    private ProcessCameraProvider cameraProvider;
    private Camera camera;
    private ImageCapture imageCapture;
    private Drawable savedWebViewBackground;
    private boolean webViewMadeTransparent = false;
    private boolean frontFacing = false;
    private File lastStill;
    private final ExecutorService captureExecutor = Executors.newSingleThreadExecutor();

    // ---- start / stop ------------------------------------------------------

    @PluginMethod
    public void start(PluginCall call) {
        if (getPermissionState("camera") != PermissionState.GRANTED) {
            requestPermissionForAlias("camera", call, "cameraPermissionCallback");
            return;
        }
        startInternal(call);
    }

    @PermissionCallback
    private void cameraPermissionCallback(PluginCall call) {
        if (getPermissionState("camera") == PermissionState.GRANTED) {
            startInternal(call);
        } else {
            call.reject("Camera permission was denied", "NotAllowedError");
        }
    }

    private void startInternal(PluginCall call) {
        final boolean wantFront = "front".equals(call.getString("facing", "back"));
        final float wantZoom = call.getFloat("zoom", 1f);
        getActivity().runOnUiThread(() -> {
            try {
                ensurePreviewView();
                applyRect(call);
                makeWebViewTransparent();
            } catch (Exception e) {
                call.reject("Could not prepare camera view: " + e.getMessage());
                return;
            }
            ListenableFuture<ProcessCameraProvider> future = ProcessCameraProvider.getInstance(getContext());
            future.addListener(() -> {
                try {
                    cameraProvider = future.get();
                    bind(call, wantFront, wantZoom);
                } catch (Exception e) {
                    Log.w(TAG, "camera provider failed", e);
                    call.reject("Could not open the camera: " + e.getMessage());
                }
            }, ContextCompat.getMainExecutor(getContext()));
        });
    }

    private void bind(PluginCall call, boolean wantFront, float wantZoom) {
        if (cameraProvider == null || previewView == null) {
            call.reject("Camera view is not ready");
            return;
        }
        cameraProvider.unbindAll();
        CameraSelector selector = wantFront ? CameraSelector.DEFAULT_FRONT_CAMERA : CameraSelector.DEFAULT_BACK_CAMERA;
        try {
            if (!cameraProvider.hasCamera(selector)) {
                selector = wantFront ? CameraSelector.DEFAULT_BACK_CAMERA : CameraSelector.DEFAULT_FRONT_CAMERA;
                wantFront = !wantFront;
            }
        } catch (Exception ignored) {
            /* hasCamera can throw on odd HALs — try the requested one anyway */
        }
        frontFacing = wantFront;

        // 4:3 = the whole sensor. 16:9 would crop the sides off a portrait shot.
        ResolutionSelector previewRes = new ResolutionSelector.Builder()
            .setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY)
            .build();
        ResolutionSelector stillRes = new ResolutionSelector.Builder()
            .setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY)
            .setResolutionStrategy(new ResolutionStrategy(
                new Size(STILL_MAX_LONG_EDGE, STILL_MAX_LONG_EDGE * 3 / 4),
                ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER
            ))
            .build();

        int rotation = displayRotation();
        Preview preview = new Preview.Builder()
            .setResolutionSelector(previewRes)
            .setTargetRotation(rotation)
            .build();
        preview.setSurfaceProvider(previewView.getSurfaceProvider());
        imageCapture = new ImageCapture.Builder()
            .setResolutionSelector(stillRes)
            .setCaptureMode(ImageCapture.CAPTURE_MODE_MINIMIZE_LATENCY)
            .setTargetRotation(rotation)
            .build();

        try {
            camera = cameraProvider.bindToLifecycle((LifecycleOwner) getActivity(), selector, preview, imageCapture);
        } catch (Exception e) {
            Log.w(TAG, "bind failed", e);
            call.reject("Could not open the camera: " + e.getMessage());
            return;
        }

        float zoomMin = 1f;
        float zoomMax = 1f;
        ZoomState zs = camera.getCameraInfo().getZoomState().getValue();
        if (zs != null) {
            zoomMin = zs.getMinZoomRatio();
            zoomMax = zs.getMaxZoomRatio();
        }
        float startZoom = Math.max(zoomMin, Math.min(zoomMax, wantZoom > 0 ? wantZoom : 1f));
        try {
            camera.getCameraControl().setZoomRatio(startZoom);
        } catch (Exception ignored) {
            /* stays at the camera default (1×) */
        }

        JSObject ret = new JSObject();
        ret.put("facing", frontFacing ? "front" : "back");
        ret.put("zoomMin", zoomMin);
        ret.put("zoomMax", zoomMax);
        ret.put("zoom", startZoom);
        ret.put("hasFlash", camera.getCameraInfo().hasFlashUnit());
        call.resolve(ret);
    }

    @PluginMethod
    public void stop(PluginCall call) {
        getActivity().runOnUiThread(() -> {
            stopInternal();
            call.resolve();
        });
    }

    private void stopInternal() {
        try {
            if (camera != null && camera.getCameraInfo().hasFlashUnit()) {
                camera.getCameraControl().enableTorch(false);
            }
        } catch (Exception ignored) {
            /* already closed */
        }
        try {
            if (cameraProvider != null) cameraProvider.unbindAll();
        } catch (Exception ignored) {
            /* already unbound */
        }
        camera = null;
        imageCapture = null;
        if (previewView != null) {
            ViewGroup parent = (ViewGroup) previewView.getParent();
            if (parent != null) parent.removeView(previewView);
            previewView = null;
        }
        restoreWebViewBackground();
    }

    @Override
    protected void handleOnDestroy() {
        stopInternal();
        captureExecutor.shutdown();
        super.handleOnDestroy();
    }

    // ---- live controls -----------------------------------------------------

    @PluginMethod
    public void setRect(PluginCall call) {
        getActivity().runOnUiThread(() -> {
            if (previewView != null) applyRect(call);
            call.resolve();
        });
    }

    @PluginMethod
    public void setZoom(PluginCall call) {
        float ratio = call.getFloat("ratio", 1f);
        if (camera == null) {
            call.reject("Camera is not running");
            return;
        }
        ZoomState zs = camera.getCameraInfo().getZoomState().getValue();
        if (zs != null) ratio = Math.max(zs.getMinZoomRatio(), Math.min(zs.getMaxZoomRatio(), ratio));
        camera.getCameraControl().setZoomRatio(ratio);
        JSObject ret = new JSObject();
        ret.put("zoom", ratio);
        call.resolve(ret);
    }

    @PluginMethod
    public void setTorch(PluginCall call) {
        boolean on = Boolean.TRUE.equals(call.getBoolean("on", false));
        if (camera == null || !camera.getCameraInfo().hasFlashUnit()) {
            call.reject("Flash is not available");
            return;
        }
        camera.getCameraControl().enableTorch(on);
        call.resolve();
    }

    // ---- capture -----------------------------------------------------------

    @PluginMethod
    public void capture(PluginCall call) {
        ImageCapture ic = imageCapture;
        if (ic == null) {
            call.reject("Camera is not running");
            return;
        }
        ic.setTargetRotation(displayRotation());
        ic.takePicture(captureExecutor, new ImageCapture.OnImageCapturedCallback() {
            @Override
            public void onCaptureSuccess(@NonNull ImageProxy image) {
                try {
                    byte[] jpeg = uprightJpeg(image);
                    File out = new File(getContext().getCacheDir(), "hub_cam_" + System.currentTimeMillis() + ".jpg");
                    try (FileOutputStream os = new FileOutputStream(out)) {
                        os.write(jpeg);
                    }
                    File prev = lastStill;
                    lastStill = out;
                    if (prev != null && !prev.equals(out)) {
                        //noinspection ResultOfMethodCallIgnored
                        prev.delete();
                    }
                    JSObject ret = new JSObject();
                    ret.put("path", out.getAbsolutePath());
                    call.resolve(ret);
                } catch (Exception e) {
                    Log.w(TAG, "still encode failed", e);
                    call.reject("Could not save the photo: " + e.getMessage());
                } finally {
                    image.close();
                }
            }

            @Override
            public void onError(@NonNull ImageCaptureException e) {
                Log.w(TAG, "still capture failed", e);
                call.reject("Could not take the photo: " + e.getMessage());
            }
        });
    }

    /** JPEG bytes turned so the picture is upright (CameraX reports the turn, it does not apply it). */
    private byte[] uprightJpeg(ImageProxy image) {
        ByteBuffer buf = image.getPlanes()[0].getBuffer();
        byte[] jpeg = new byte[buf.remaining()];
        buf.get(jpeg);
        int degrees = image.getImageInfo().getRotationDegrees();
        if (degrees % 360 == 0) return jpeg;
        Bitmap bmp = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.length);
        if (bmp == null) return jpeg;
        Matrix m = new Matrix();
        m.postRotate(degrees);
        Bitmap rotated = Bitmap.createBitmap(bmp, 0, 0, bmp.getWidth(), bmp.getHeight(), m, true);
        if (rotated != bmp) bmp.recycle();
        ByteArrayOutputStream os = new ByteArrayOutputStream();
        rotated.compress(Bitmap.CompressFormat.JPEG, STILL_JPEG_QUALITY, os);
        rotated.recycle();
        return os.toByteArray();
    }

    // ---- view plumbing -----------------------------------------------------

    private WebView webView() {
        return getBridge() != null ? getBridge().getWebView() : null;
    }

    private void ensurePreviewView() {
        if (previewView != null) return;
        WebView wv = webView();
        if (wv == null || !(wv.getParent() instanceof ViewGroup)) {
            throw new IllegalStateException("WebView not attached");
        }
        ViewGroup parent = (ViewGroup) wv.getParent();
        previewView = new PreviewView(getContext());
        // TextureView mode composites cleanly under a transparent WebView.
        previewView.setImplementationMode(PreviewView.ImplementationMode.COMPATIBLE);
        previewView.setScaleType(PreviewView.ScaleType.FILL_CENTER);
        previewView.setBackgroundColor(Color.BLACK);
        previewView.setClickable(false);
        previewView.setFocusable(false);
        previewView.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        parent.addView(previewView, 0, new ViewGroup.LayoutParams(1, 1));
    }

    /** Rect arrives in CSS pixels relative to the WebView viewport. */
    private void applyRect(PluginCall call) {
        WebView wv = webView();
        if (previewView == null || wv == null) return;
        float density = getContext().getResources().getDisplayMetrics().density;
        float x = call.getFloat("x", 0f) * density;
        float y = call.getFloat("y", 0f) * density;
        int w = Math.max(1, Math.round(call.getFloat("width", 1f) * density));
        int h = Math.max(1, Math.round(call.getFloat("height", 1f) * density));
        ViewGroup.LayoutParams lp = previewView.getLayoutParams();
        if (lp == null) lp = new ViewGroup.LayoutParams(w, h);
        lp.width = w;
        lp.height = h;
        previewView.setLayoutParams(lp);
        previewView.setX(wv.getX() + x);
        previewView.setY(wv.getY() + y);
    }

    private void makeWebViewTransparent() {
        WebView wv = webView();
        if (wv == null || webViewMadeTransparent) return;
        savedWebViewBackground = wv.getBackground();
        wv.setBackgroundColor(Color.TRANSPARENT);
        webViewMadeTransparent = true;
    }

    private void restoreWebViewBackground() {
        WebView wv = webView();
        if (wv == null || !webViewMadeTransparent) return;
        if (savedWebViewBackground != null) wv.setBackground(savedWebViewBackground);
        else wv.setBackgroundColor(Color.WHITE);
        webViewMadeTransparent = false;
        savedWebViewBackground = null;
    }

    private int displayRotation() {
        try {
            return getActivity().getWindowManager().getDefaultDisplay().getRotation();
        } catch (Exception e) {
            return Surface.ROTATION_0;
        }
    }
}

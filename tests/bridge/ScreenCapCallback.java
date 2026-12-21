package com.huawei.hosscrcpy.api;
public interface ScreenCapCallback {
    void onReady();
    void onData(java.nio.ByteBuffer data);
    void onException(Throwable error);
}

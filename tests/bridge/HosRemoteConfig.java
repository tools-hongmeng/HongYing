package com.huawei.hosscrcpy.api;
public class HosRemoteConfig {
    private final boolean viaCore;
    public HosRemoteConfig(String address) {
        viaCore = address.equals("192.168.78.9:12345");
        check(viaCore || address.equals("offline.invalid:0"));
    }
    private void check(boolean b) { if (!b) throw new AssertionError(); }
    public void setIp(String v) { check(v.equals("127.0.0.1")); }
    public void setHdcPath(String v) { check(v.endsWith(viaCore ? "/offline/Resources/runtime/hdc" : "/fake-hdc")); }
    public void setHdcPort(String v) { check(v.equals(viaCore ? System.getenv("OHOS_HDC_SERVER_PORT") : "0")); }
    public void setScale(int v) { check(v == 1); }
    public void setFrameRate(int v) { check(v == (viaCore ? 50 : 120)); }
    public void setBitRate(int v) { check(v == (viaCore ? 16 : 30)); }
    public void setIFrameInterval(int v) { check(v == 1000); }
}

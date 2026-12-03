# FFmpeg custom AVIO resolves these callbacks on the concrete source through JNI.
-keepclassmembers class * implements dev.ylplayer.yl_player_android.YlNativeByteSource {
    int read(java.nio.ByteBuffer);
    long seek(long, int);
    long seekTime(long);
}

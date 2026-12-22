# youtubedl-android unpacks Python with Commons Compress. ExtraFieldUtils
# registers ZIP fields by calling Class.newInstance() on their class literals.
# R8 can rename them, but must keep the classes concrete and constructible.
-keep,allowobfuscation class org.apache.commons.compress.archivers.zip.* implements org.apache.commons.compress.archivers.zip.ZipExtraField {
    public <init>();
}

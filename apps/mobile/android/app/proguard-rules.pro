# WorkManager (used by Google Mobile Ads) finds its Room database by class
# name at start-up. Without these, R8 shrinks/renames it and the release app
# crashes on launch: "Failed to create an instance of androidx.work.impl.WorkDatabase".
-keep class * extends androidx.room.RoomDatabase { <init>(); }
-keep class androidx.work.impl.WorkDatabase { *; }
-keep class androidx.work.impl.WorkDatabase_Impl { *; }

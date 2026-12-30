package dev.patchlane.flutter;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;

/**
 * Holds no data. Android makes the providers of an app before anything else
 * of it runs, which is the one place a plugin's code runs ahead of the
 * Flutter engine: {@link CodepushGuard} decides there whether this launch may
 * load the stored native patch.
 */
public class CodepushGuardProvider extends ContentProvider {
  @Override
  public boolean onCreate() {
    CodepushGuard.check(getContext());
    return true;
  }

  @Override
  public Cursor query(Uri uri, String[] projection, String selection, String[] args, String order) {
    return null;
  }

  @Override
  public String getType(Uri uri) {
    return null;
  }

  @Override
  public Uri insert(Uri uri, ContentValues values) {
    return null;
  }

  @Override
  public int delete(Uri uri, String selection, String[] args) {
    return 0;
  }

  @Override
  public int update(Uri uri, ContentValues values, String selection, String[] args) {
    return 0;
  }
}

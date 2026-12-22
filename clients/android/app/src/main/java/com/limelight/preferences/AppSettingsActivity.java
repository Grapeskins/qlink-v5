package com.limelight.preferences;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.res.Configuration;
import android.graphics.Typeface;
import android.os.Build;
import android.os.Bundle;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.BuildConfig;
import com.limelight.LimeLog;
import com.limelight.QLinkApkUpdater;
import com.limelight.R;
import com.limelight.ui.SideLanternTheme;
import com.limelight.ui.TvFocusHelper;
import com.limelight.utils.DiagnosticsLogExporter;
import com.limelight.utils.UiHelper;

import java.io.File;

/**
 * SideLantern App Settings screen:
 * In-app language switcher (Follow System / Simplified Chinese / English),
 * Diagnostics log export, and About section displaying app version and build git commit hash.
 */
public class AppSettingsActivity extends Activity {

    private boolean isExportingLogs = false;
    private View exportLogsRow;
    private TextView exportLogsSubtitleTv;
    private TextView exportLogsChevronTv;
    private ProgressBar exportLogsProgressBar;

    @Override
    protected void attachBaseContext(Context newBase) {
        super.attachBaseContext(AppLanguageManager.wrapContext(newBase));
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        initializeViews();
    }

    @Override
    protected void onResume() {
        super.onResume();
        SideLanternTheme.applySystemBarAppearance(this);
        QLinkApkUpdater.getInstance(this).resumePendingInstallIfPermitted(this);
        View decor = getWindow().getDecorView();
        if (decor != null) {
            decor.requestApplyInsets();
        }
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        initializeViews();
    }

    private void initializeViews() {
        int bg = SideLanternTheme.background(this);
        int surface = SideLanternTheme.surface(this);
        int primary = SideLanternTheme.textPrimary(this);
        int secondary = SideLanternTheme.textSecondary(this);
        int dividerColor = SideLanternTheme.divider(this);
        int accent = SideLanternTheme.accent(this);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(bg);

        ScrollView scrollView = new ScrollView(this);
        scrollView.setFillViewport(true);
        scrollView.setBackgroundColor(bg);
        TvFocusHelper.allowChildFocusOverflow(scrollView);

        LinearLayout contentStack = new LinearLayout(this);
        contentStack.setOrientation(LinearLayout.VERTICAL);
        contentStack.setPadding(dp(18), dp(18), dp(18), dp(32));
        TvFocusHelper.allowChildFocusOverflow(contentStack);
        scrollView.addView(contentStack, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        root.addView(scrollView, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        // Top Bar: Back (‹) + Title
        LinearLayout topBar = new LinearLayout(this);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);
        TvFocusHelper.allowChildFocusOverflow(topBar);
        LinearLayout.LayoutParams topLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        topLp.bottomMargin = dp(18);

        TextView backBtn = new TextView(this);
        backBtn.setText("‹");
        backBtn.setTextColor(primary);
        backBtn.setTextSize(30);
        backBtn.setGravity(Gravity.CENTER);
        backBtn.setContentDescription(getString(R.string.sl_back));
        backBtn.setOnClickListener(v -> finish());
        TvFocusHelper.applyFocusRing(backBtn, 10f);
        topBar.addView(backBtn, new LinearLayout.LayoutParams(dp(40), dp(44)));

        TextView titleTv = new TextView(this);
        titleTv.setText(R.string.sl_app_settings_title);
        titleTv.setTextColor(primary);
        titleTv.setTextSize(22);
        titleTv.setTypeface(null, Typeface.BOLD);
        titleTv.setPadding(dp(4), 0, 0, 0);
        titleTv.setMaxLines(1);
        titleTv.setEllipsize(TextUtils.TruncateAt.END);
        topBar.addView(titleTv, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        contentStack.addView(topBar, topLp);

        // Section 1: Language
        contentStack.addView(createSectionHeader(R.string.sl_app_settings_language, secondary));

        LinearLayout langCard = createCardContainer(surface);
        String currentLang = AppLanguageManager.getLanguage(this);

        View firstLangRow = createLanguageRow(
                getString(R.string.sl_app_settings_lang_system),
                AppLanguageManager.LANG_SYSTEM,
                currentLang,
                primary,
                accent);
        langCard.addView(firstLangRow);
        langCard.addView(createCardDivider(dividerColor));
        langCard.addView(createLanguageRow(
                getString(R.string.sl_app_settings_lang_zh_cn),
                AppLanguageManager.LANG_ZH_CN,
                currentLang,
                primary,
                accent));
        langCard.addView(createCardDivider(dividerColor));
        langCard.addView(createLanguageRow(
                getString(R.string.sl_app_settings_lang_en),
                AppLanguageManager.LANG_EN,
                currentLang,
                primary,
                accent));

        LinearLayout.LayoutParams langCardLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        langCardLp.bottomMargin = dp(22);
        contentStack.addView(langCard, langCardLp);

        // Section 2: Diagnostics
        contentStack.addView(createSectionHeader(R.string.sl_app_settings_diagnostics, secondary));

        LinearLayout diagnosticsCard = createCardContainer(surface);
        diagnosticsCard.addView(createExportLogsRow(primary, secondary));

        LinearLayout.LayoutParams diagCardLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        diagCardLp.bottomMargin = dp(22);
        contentStack.addView(diagnosticsCard, diagCardLp);
        updateExportLogsRowState();

        // Section 3: About
        contentStack.addView(createSectionHeader(R.string.sl_app_settings_about, secondary));

        LinearLayout aboutCard = createCardContainer(surface);
        String versionDisplay = AppLanguageManager.formatVersionDisplay(
                BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE);
        String gitCommit = BuildConfig.GIT_COMMIT;

        aboutCard.addView(createInfoRow(
                getString(R.string.sl_app_settings_app_name),
                "SideLantern",
                false,
                primary,
                secondary,
                null));
        aboutCard.addView(createCardDivider(dividerColor));
        aboutCard.addView(createInfoRow(
                getString(R.string.sl_app_settings_version),
                versionDisplay,
                false,
                primary,
                secondary,
                v -> copyBuildInfo()));
        aboutCard.addView(createCardDivider(dividerColor));
        aboutCard.addView(createInfoRow(
                getString(R.string.sl_app_settings_commit),
                gitCommit,
                true,
                primary,
                secondary,
                v -> copyBuildInfo()));
        aboutCard.addView(createCardDivider(dividerColor));
        aboutCard.addView(createInfoRow(
                "检查更新",
                "在线一键升级",
                false,
                primary,
                accent,
                v -> QLinkApkUpdater.getInstance(AppSettingsActivity.this).checkAsyncWithDialog(AppSettingsActivity.this, true)));

        contentStack.addView(aboutCard, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        setContentView(root);
        UiHelper.notifyNewRootView(this);
        SideLanternTheme.applySystemBarAppearance(this);

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            setShouldDockBigOverlays(false);
        }

        contentStack.post(() -> TvFocusHelper.requestInitialTvFocus(contentStack, firstLangRow));
    }

    private TextView createSectionHeader(int textRes, int textColor) {
        TextView header = new TextView(this);
        header.setText(textRes);
        header.setTextColor(textColor);
        header.setTextSize(14);
        header.setTypeface(null, Typeface.BOLD);
        header.setPadding(dp(4), dp(4), dp(4), dp(8));
        return header;
    }

    private LinearLayout createCardContainer(int surfaceColor) {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(SideLanternTheme.roundedRect(surfaceColor, dp(14)));
        card.setClipToOutline(true);
        return card;
    }

    private View createCardDivider(int dividerColor) {
        View divider = new View(this);
        divider.setBackgroundColor(dividerColor);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, Math.max(1, dp(0.5f)));
        lp.leftMargin = dp(16);
        divider.setLayoutParams(lp);
        return divider;
    }

    private View createLanguageRow(String label, final String langCode, String currentLang,
                                   int primaryColor, int accentColor) {
        boolean selected = langCode.equals(currentLang);
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setMinimumHeight(dp(54));
        row.setPadding(dp(16), dp(14), dp(16), dp(14));
        applySelectableBackground(row);

        TextView labelTv = new TextView(this);
        labelTv.setText(label);
        labelTv.setTextColor(primaryColor);
        labelTv.setTextSize(16);
        labelTv.setTypeface(null, selected ? Typeface.BOLD : Typeface.NORMAL);
        row.addView(labelTv, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView checkTv = new TextView(this);
        checkTv.setText("✓");
        checkTv.setTextColor(accentColor);
        checkTv.setTextSize(18);
        checkTv.setTypeface(null, Typeface.BOLD);
        checkTv.setVisibility(selected ? View.VISIBLE : View.INVISIBLE);
        row.addView(checkTv, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        row.setOnClickListener(v -> {
            if (!langCode.equals(AppLanguageManager.getLanguage(this))) {
                AppLanguageManager.setLanguage(this, langCode);
                recreate();
            }
        });
        TvFocusHelper.applyFocusRing(row, 8f);
        return row;
    }

    private View createExportLogsRow(int primaryColor, int secondaryColor) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setMinimumHeight(dp(60));
        row.setPadding(dp(16), dp(14), dp(16), dp(14));
        applySelectableBackground(row);

        LinearLayout textCol = new LinearLayout(this);
        textCol.setOrientation(LinearLayout.VERTICAL);

        TextView titleTv = new TextView(this);
        titleTv.setText(R.string.sl_app_settings_export_logs);
        titleTv.setTextColor(primaryColor);
        titleTv.setTextSize(16);
        textCol.addView(titleTv, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        TextView subtitleTv = new TextView(this);
        subtitleTv.setText(R.string.sl_app_settings_export_logs_summary);
        subtitleTv.setTextColor(secondaryColor);
        subtitleTv.setTextSize(13);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLp.topMargin = dp(3);
        textCol.addView(subtitleTv, subLp);

        LinearLayout.LayoutParams textColLp = new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        textColLp.rightMargin = dp(12);
        row.addView(textCol, textColLp);

        ProgressBar progressBar = new ProgressBar(this, null, android.R.attr.progressBarStyleSmall);
        progressBar.setIndeterminate(true);
        progressBar.setVisibility(View.GONE);
        row.addView(progressBar, new LinearLayout.LayoutParams(dp(20), dp(20)));

        TextView chevronTv = new TextView(this);
        chevronTv.setText("›");
        chevronTv.setTextColor(secondaryColor);
        chevronTv.setTextSize(22);
        chevronTv.setGravity(Gravity.CENTER);
        row.addView(chevronTv, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        row.setOnClickListener(v -> triggerExportLogs());
        TvFocusHelper.applyFocusRing(row, 8f);

        this.exportLogsRow = row;
        this.exportLogsSubtitleTv = subtitleTv;
        this.exportLogsChevronTv = chevronTv;
        this.exportLogsProgressBar = progressBar;
        return row;
    }

    private void updateExportLogsRowState() {
        if (exportLogsRow == null) {
            return;
        }
        exportLogsRow.setEnabled(!isExportingLogs);
        exportLogsRow.setClickable(!isExportingLogs);
        exportLogsRow.setAlpha(isExportingLogs ? 0.6f : 1f);
        if (exportLogsSubtitleTv != null) {
            exportLogsSubtitleTv.setText(isExportingLogs
                    ? R.string.sl_app_settings_export_logs_exporting
                    : R.string.sl_app_settings_export_logs_summary);
        }
        if (exportLogsProgressBar != null) {
            exportLogsProgressBar.setVisibility(isExportingLogs ? View.VISIBLE : View.GONE);
        }
        if (exportLogsChevronTv != null) {
            exportLogsChevronTv.setVisibility(isExportingLogs ? View.GONE : View.VISIBLE);
        }
    }

    private void triggerExportLogs() {
        if (isExportingLogs) {
            return;
        }
        isExportingLogs = true;
        updateExportLogsRowState();

        final Context appContext = getApplicationContext();
        Thread exportThread = new Thread(() -> {
            File exportedFile = null;
            Throwable failure = null;
            try {
                exportedFile = DiagnosticsLogExporter.exportLogs(appContext);
            } catch (Throwable t) {
                failure = t;
                LimeLog.warning("Diagnostics log export failed: " + t.getMessage());
            }

            final File resultFile = exportedFile;
            final Throwable resultError = failure;
            runOnUiThread(() -> {
                isExportingLogs = false;
                updateExportLogsRowState();
                if (isFinishing() || isDestroyed()) {
                    return;
                }
                if (resultError != null || resultFile == null) {
                    Toast.makeText(
                            AppSettingsActivity.this,
                            R.string.sl_app_settings_export_logs_failed,
                            Toast.LENGTH_SHORT).show();
                    return;
                }
                boolean launched = DiagnosticsLogExporter.shareLogFile(
                        AppSettingsActivity.this,
                        resultFile,
                        getString(R.string.sl_app_settings_export_logs_chooser));
                if (!launched) {
                    Toast.makeText(
                            AppSettingsActivity.this,
                            R.string.sl_app_settings_export_logs_failed,
                            Toast.LENGTH_SHORT).show();
                }
            });
        }, "DiagnosticsLogExport");
        exportThread.setDaemon(true);
        exportThread.start();
    }

    private View createInfoRow(String label, String value, boolean monospace,
                               int primaryColor, int secondaryColor, View.OnClickListener onClick) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setMinimumHeight(dp(54));
        row.setPadding(dp(16), dp(14), dp(16), dp(14));
        if (onClick != null) {
            applySelectableBackground(row);
            row.setOnClickListener(onClick);
            TvFocusHelper.applyFocusRing(row, 8f);
        }

        TextView labelTv = new TextView(this);
        labelTv.setText(label);
        labelTv.setTextColor(primaryColor);
        labelTv.setTextSize(16);
        row.addView(labelTv, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        TextView valueTv = new TextView(this);
        valueTv.setText(value);
        valueTv.setTextColor(secondaryColor);
        valueTv.setTextSize(15);
        valueTv.setGravity(Gravity.END);
        valueTv.setMaxLines(1);
        valueTv.setEllipsize(TextUtils.TruncateAt.END);
        if (monospace) {
            valueTv.setTypeface(Typeface.MONOSPACE);
        }
        LinearLayout.LayoutParams valueLp = new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        valueLp.leftMargin = dp(16);
        row.addView(valueTv, valueLp);

        return row;
    }

    private void applySelectableBackground(View view) {
        TypedValue outValue = new TypedValue();
        if (getTheme().resolveAttribute(android.R.attr.selectableItemBackground, outValue, true)) {
            view.setBackgroundResource(outValue.resourceId);
        }
    }

    private void copyBuildInfo() {
        String summary = AppLanguageManager.formatBuildSummary(
                BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, BuildConfig.GIT_COMMIT);
        ClipboardManager clipboard = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (clipboard != null) {
            clipboard.setPrimaryClip(ClipData.newPlainText("SideLantern Build", summary));
            Toast.makeText(this, getString(R.string.sl_app_settings_build_copied, summary), Toast.LENGTH_SHORT).show();
        }
    }

    private int dp(float v) {
        return SideLanternTheme.dp(this, v);
    }
}

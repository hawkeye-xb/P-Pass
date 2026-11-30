package com.hawkeyexb.ppass.backup.flow

/**
 * Production-backup boundary between the Flow engine and the frozen legacy `backup` batch cluster.
 * Flow must not call or import BackupWorker, BackupRunner, ConfirmedStore, ReuploadQueue,
 * WatermarkStore, or the legacy manifest/push/commit protocol.
 */
internal object FlowBoundary

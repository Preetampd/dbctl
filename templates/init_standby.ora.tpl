# Managed by dbctl - parameter file for the standby, created BEFORE the restore
# (DUPLICATE_METHOD=backup, STANDBY_SPFILE=create). dbctl turns it into the spfile itself.
db_name='@@DB_NAME@@'
db_unique_name='@@THIS_UNIQUE@@'
@@STBY_EXTRA@@
sga_target=@@STANDBY_SGA@@
pga_aggregate_target=@@STANDBY_PGA@@
processes=300
remote_login_passwordfile='EXCLUSIVE'
audit_file_dest='@@ORACLE_BASE@@/admin/@@THIS_UNIQUE@@/adump'
control_files='@@DATA_DEST@@/@@THIS_UNIQUE@@/control01.ctl','@@FRA_DEST@@/@@THIS_UNIQUE@@/control02.ctl'
db_create_file_dest='@@DATA_DEST@@'
db_recovery_file_dest='@@FRA_DEST@@'
db_recovery_file_dest_size=@@FRA_SIZE_GB@@G
log_archive_config='DG_CONFIG=(@@STBY_DG_CONFIG@@)'
log_archive_dest_1='LOCATION=USE_DB_RECOVERY_FILE_DEST VALID_FOR=(ALL_LOGFILES,ALL_ROLES) DB_UNIQUE_NAME=@@THIS_UNIQUE@@'
log_archive_dest_2='@@STBY_DEST2@@'
log_archive_dest_state_2='ENABLE'
fal_server='@@STBY_FAL@@'
standby_file_management='AUTO'
dg_broker_start=TRUE

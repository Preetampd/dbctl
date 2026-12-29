Per-server overrides
--------------------
A file named <short host name>.conf in this folder is read after the main configuration, but only
on that server. Use it for settings that differ from one server to the next, for example:

    # conf/hosts.d/srv2.conf
    DATA_DEST=/data/oradata
    DB_TOTAL_MEMORY_MB=8192
    ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_2

Precedence (lowest to highest): defaults < conf/dbctl.conf < TARGET_DB_NAMES < this folder < --set.
`dbctl.sh remote ...` copies the matching file to each server automatically.

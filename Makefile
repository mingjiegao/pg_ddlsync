# contrib/pg_ddlsync/Makefile

MODULE_big = pg_ddlsync
OBJS = \
	$(WIN32RES) \
	pg_ddlsync.o

EXTENSION = pg_ddlsync
DATA = pg_ddlsync--1.0.sql
PGFILEDESC = "pg_ddlsync - automatic DDL synchronization over native logical replication"

REGRESS = pg_ddlsync
REGRESS_OPTS = --temp-config=$(top_srcdir)/contrib/pg_ddlsync/pg_ddlsync.conf
NO_INSTALLCHECK = 1

TAP_TESTS = 1

ifeq ($(wildcard ../../src/Makefile.global),)
USE_PGXS = 1
endif

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = contrib/pg_ddlsync
top_builddir = ../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif

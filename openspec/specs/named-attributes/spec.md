# named-attributes Specification

## Purpose

Keeping a Mac file's extended attributes (Finder tags, quarantine, provenance) inside the file as named attributes, so that no `._` AppleDouble files are needed.

## Requirements

### Requirement: Named attributes stored as user xattrs
OPENATTR (RFC 8881 §5.3) SHALL expose a file's or directory's `user.*` xattrs as a named-attribute directory. Creating, reading, writing, listing and removing named attributes SHALL act on those xattrs.

#### Scenario: Finder tag from a Mac
- **WHEN** a Mac mounted with `namedattr` runs `xattr -w com.apple.FinderInfo ...` on a file
- **THEN** the NAS file has the matching `user.` xattr

#### Scenario: List and delete
- **WHEN** the Mac runs `xattr -l` and then `xattr -d` on that file
- **THEN** the attribute is listed and then removed

### Requirement: Attribute directory typed NF4ATTRDIR
The named-attribute directory SHALL report type NF4ATTRDIR (8), and each named attribute SHALL report type NF4NAMEDATTR.

#### Scenario: Attribute directory type
- **WHEN** a client does OPENATTR on a file and GETATTR `type` on the result and on an attribute inside it
- **THEN** they report NF4ATTRDIR and NF4NAMEDATTR

### Requirement: VERIFY and NVERIFY
VERIFY and NVERIFY SHALL be supported.

#### Scenario: Mac attribute read
- **WHEN** the Mac sends NVERIFY in a named-attribute read compound
- **THEN** it is evaluated, not answered NOTSUPP

### Requirement: Attribute size limits
A named-attribute WRITE, or SETATTR of size, past 64 KiB SHALL answer NFS4ERR_FBIG. A write the filesystem refuses (ENOSPC, E2BIG, ERANGE) SHALL answer NFS4ERR_NOSPC.

#### Scenario: Oversized value on ext4
- **WHEN** a Mac writes an attribute value larger than ext4's per-file xattr space
- **THEN** the write answers NOSPC

#### Scenario: Value past 64 KiB
- **WHEN** a client writes a named attribute at an offset that ends past 64 KiB
- **THEN** the write answers FBIG

### Requirement: RFC 8276 xattr operations unsupported
GETXATTR, SETXATTR, LISTXATTRS and REMOVEXATTR SHALL answer NFS4ERR_NOTSUPP.

#### Scenario: Linux getfattr
- **WHEN** a Linux 4.2 client sends GETXATTR
- **THEN** barge answers NFS4ERR_NOTSUPP

### Requirement: Stateids for named-attribute READ and WRITE
READ of a named attribute SHALL take the stateid of an open of it, a lock under one, or the anonymous or bypass stateid. WRITE of a named attribute SHALL take an open of it with write access, or the anonymous or bypass stateid; with those two values the WRITE SHALL follow the WRITE rules for special stateids in access-control and SHALL ask the file's mode. Any other stateid, the one CLOSE leaves included, SHALL answer NFS4ERR_BAD_STATEID.

#### Scenario: Mac writes back an attribute after its CLOSE
- **GIVEN** a Mac mounted with `namedattr` has closed a named attribute it wrote
- **WHEN** it sends the cached value as WRITE with the bypass stateid
- **THEN** the WRITE succeeds

#### Scenario: The stateid CLOSE leaves
- **WHEN** a compound sends CLOSE on a named attribute, then WRITE with the current stateid
- **THEN** the WRITE answers NFS4ERR_BAD_STATEID

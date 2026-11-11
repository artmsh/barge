meta:
  id: nfs4_xdr
  title: ONC RPC call and NFSv4.1 session arguments (RFC 5531, RFC 8881)
  endian: be
doc: |
  The XDR structures barge decodes before it can route a request: the RPC
  call header with its AUTH_SYS credential, the COMPOUND header, and the
  arguments of the operations that set up and use a session.

  This file is a library of types. A COMPOUND is decoded one operation at
  a time, because an operation that fails ends the compound and what
  follows it is never looked at, so each type is read on its own from the
  position the previous one left.

  Limits the protocol puts on a field are `valid` keys, each of a
  different kind, so that the caller can tell them apart by the error.
types:
  opaque:
    doc: Variable-length opaque data, padded with zeroes to a multiple of four bytes.
    seq:
      - id: len
        type: u4
      - id: data
        size: len
      - id: padding
        size: (4 - len % 4) % 4
  rpc_call:
    doc: RFC 5531 section 9, up to the procedure's own arguments.
    seq:
      - id: xid
        type: u4
      - id: msg_type
        type: u4
        valid: 0
        doc: CALL
      - id: rpc_version
        type: u4
        valid:
          min: 2
          max: 2
      - id: prog
        type: u4
      - id: vers
        type: u4
      - id: procedure
        type: u4
      - id: cred_flavor
        type: u4
        enum: auth_flavor
      - id: len_cred
        type: u4
      - id: cred
        size: len_cred
        type:
          switch-on: cred_flavor
          cases:
            'auth_flavor::sys': auth_sys
      - id: cred_padding
        size: (4 - len_cred % 4) % 4
      - id: verf_flavor
        type: u4
      - id: verf
        type: opaque
      - id: args
        size-eos: true
  auth_sys:
    doc: RFC 5531 appendix A. The group list itself is not read, only its length.
    seq:
      - id: stamp
        type: u4
      - id: machine
        type: opaque
      - id: uid
        type: u4
      - id: gid
        type: u4
      - id: num_gids
        type: u4
  compound_header:
    doc: COMPOUND4args up to the first operation.
    seq:
      - id: tag
        type: opaque
      - id: minorversion
        type: u4
      - id: num_ops
        type: u4
  sequence_args:
    doc: SEQUENCE4args (RFC 8881 section 18.46).
    seq:
      - id: sessionid
        size: 16
      - id: sequenceid
        type: u4
      - id: slotid
        type: u4
      - id: highest_slotid
        type: u4
      - id: cachethis
        type: u4
  bind_conn_args:
    doc: BIND_CONN_TO_SESSION4args (section 18.34).
    seq:
      - id: sessionid
        size: 16
      - id: dir
        type: u4
      - id: use_conn_in_rdma_mode
        type: u4
  exchange_id_args:
    doc: |
      EXCHANGE_ID4args (section 18.35), for a client that asks for no state
      protection and names at most one implementation.
    seq:
      - id: verifier
        size: 8
      - id: ownerid
        type: opaque
      - id: flags
        type: u4
      - id: state_protect
        type: u4
        valid: 0
        doc: SP4_NONE
      - id: num_impl_ids
        type: u4
        valid:
          max: 1
      - id: impl_ids
        type: impl_id
        repeat: expr
        repeat-expr: num_impl_ids
  impl_id:
    seq:
      - id: domain
        type: opaque
      - id: name
        type: opaque
      - id: date_seconds
        type: u8
      - id: date_nseconds
        type: u4
  channel_attrs:
    doc: channel_attrs4 (section 18.36).
    seq:
      - id: headerpadsize
        type: u4
      - id: maxrequestsize
        type: u4
      - id: maxresponsesize
        type: u4
      - id: maxresponsesize_cached
        type: u4
      - id: maxoperations
        type: u4
      - id: maxrequests
        type: u4
      - id: num_rdma_ird
        type: u4
        valid:
          max: 1
      - id: rdma_ird
        type: u4
        repeat: expr
        repeat-expr: num_rdma_ird
  create_session_args:
    doc: CREATE_SESSION4args (section 18.36).
    seq:
      - id: clientid
        type: u8
      - id: sequence
        type: u4
      - id: flags
        type: u4
      - id: fore_chan_attrs
        type: channel_attrs
      - id: back_chan_attrs
        type: channel_attrs
      - id: cb_program
        type: u4
      - id: num_sec_parms
        type: u4
      - id: sec_parms
        type: callback_sec_parms
        repeat: expr
        repeat-expr: num_sec_parms
  callback_sec_parms:
    doc: callback_sec_parms4, for the flavors barge accepts.
    seq:
      - id: flavor
        type: u4
        enum: auth_flavor
        valid:
          any-of:
            - auth_flavor::none
            - auth_flavor::sys
      - id: sys
        type: callback_auth_sys
        if: flavor == auth_flavor::sys
  callback_auth_sys:
    doc: authsys_parms in line, group list included.
    seq:
      - id: stamp
        type: u4
      - id: machine
        type: opaque
      - id: uid
        type: u4
      - id: gid
        type: u4
      - id: num_gids
        type: u4
      - id: gids
        type: u4
        repeat: expr
        repeat-expr: num_gids
enums:
  auth_flavor:
    0: none
    1: sys

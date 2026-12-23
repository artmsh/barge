# The XDR structures barge decodes before it can route a request. A library
# of types: a COMPOUND is decoded one operation at a time, so each type is
# read on its own from where the previous one stopped. Fields are named as
# barge names them, so a decoded structure converts by field name; what
# barge does not read has no name and is only stepped over.
# A limit the protocol sets is a `valid` key; `-error` names what barge
# answers when it fails.
# ONC RPC call and NFSv4.1 session arguments (RFC 5531, RFC 8881)
meta: {id: nfs4_xdr, endian: be}
enums:
  auth_flavor: {0: none, 1: sys, 6: gss}
types:
  # Variable-length opaque data, zero-padded to a multiple of four bytes.
  opaque:
    seq:
      - {id: len, type: u4}
      - {id: value, size: len}
      - {size: (4 - len % 4) % 4}  # padding
  # RFC 5531 section 9, up to the procedure's own arguments.
  rpc_call:
    seq:
      - {id: xid, type: u4}
      - {id: msg_type, type: u4, valid: 0, -error: BadCall}
      - {id: rpc_version, type: u4, valid: 2, -error: RpcVersion}
      - {id: prog, type: u4}
      - {id: vers, type: u4}
      - {id: proc, type: u4}
      - {id: flavor, type: u4, enum: auth_flavor}
      - {id: len_cred, type: u4}
      - {id: cred, size: len_cred, type: {switch-on: flavor, cases: {auth_flavor::sys: auth_sys}}}
      - {size: (4 - len_cred % 4) % 4}  # cred_padding
      - {type: u4}  # verf_flavor
      - {id: verf, type: opaque}
      - {id: args, size-eos: true}
  # RFC 5531 appendix A. The group list is not read here, only its length.
  auth_sys:
    seq:
      - {type: u4}  # stamp
      - {id: machine, type: opaque}
      - {id: uid, type: u4}
      - {id: gid, type: u4}
      - {id: gids, type: u4}
  # COMPOUND4args up to the first operation.
  compound_header:
    seq:
      - {id: tag, type: opaque}
      - {id: minorversion, type: u4}
      - {id: nops, type: u4}
  # SEQUENCE4args (RFC 8881 section 18.46).
  sequence_args:
    seq:
      - {id: sessionid, size: 16}
      - {id: sequenceid, type: u4}
      - {id: slotid, type: u4}
      - {id: highest, type: u4}
      - {id: cachethis, type: u4}
  # BIND_CONN_TO_SESSION4args (section 18.34).
  bind_conn_args:
    seq:
      - {id: sessionid, size: 16}
      - {id: dir, type: u4}
      - {type: u4}  # use_conn_in_rdma_mode
  # EXCHANGE_ID4args (section 18.35), up to what state protection adds.
  exchange_id_args:
    seq:
      - {id: verifier, size: 8}
      - {id: ownerid, type: opaque}
      - {id: flags, type: u4}
      - {id: state_protect, type: u4}
  # eia_client_impl_id, which follows at once without state protection (SP4_NONE); at most one.
  impl_id:
    seq:
      - {id: num_impl_ids, type: u4, valid: {max: 1}}
      - {id: domain, type: opaque, if: num_impl_ids == 1}
      - {id: name, type: opaque, if: num_impl_ids == 1}
      - {size: 12, if: num_impl_ids == 1}  # date
  # channel_attrs4 (section 18.36).
  channel_attrs:
    seq:
      - {id: headerpadsize, type: u4}
      - {id: maxrequestsize, type: u4}
      - {id: maxresponsesize, type: u4}
      - {id: maxresponsesize_cached, type: u4}
      - {id: maxoperations, type: u4}
      - {id: maxrequests, type: u4}
      - {id: num_rdma_ird, type: u4, valid: {max: 1}}
      - {id: rdma_ird, type: u4, if: num_rdma_ird == 1}
  # CREATE_SESSION4args (section 18.36) up to the callback credentials, which are read one at a time.
  create_session_args:
    seq:
      - {id: clientid, type: u8}
      - {id: seq, type: u4}
      - {id: flags, type: u4}
      - {id: fore, type: channel_attrs}
      - {id: back, type: channel_attrs}
      - {id: cb_program, type: u4}
      - {id: num_sec_parms, type: u4}
  # callback_sec_parms4; the group list and what RPCSEC_GSS names (a service and two handles) are skipped.
  callback_sec_parms:
    seq:
      - id: flavor
        type: u4
        enum: auth_flavor
        valid: {any-of: [auth_flavor::none, auth_flavor::sys, auth_flavor::gss]}
      - {id: sys, type: auth_sys, if: flavor == auth_flavor::sys}
      - {size: sys.gids * 4, if: flavor == auth_flavor::sys}  # gid_list
      - {type: u4, if: flavor == auth_flavor::gss}  # gcbp_service
      - {type: opaque, if: flavor == auth_flavor::gss}  # gcbp_handle_from_server
      - {type: opaque, if: flavor == auth_flavor::gss}  # gcbp_handle_from_client

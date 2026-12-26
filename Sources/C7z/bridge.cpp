// Tandem's C interface to 7-Zip's engine. Only this file and include/ are Tandem's own; the rest is 7-Zip's source.
#include "CPP/Common/Common.h"
#include "CPP/Common/MyWindows.h"
#include "CPP/Common/MyInitGuid.h"

#include "CPP/Common/MyCom.h"
#include "CPP/Common/StringConvert.h"
#include "CPP/Common/UTFConvert.h"
#include "CPP/Windows/PropVariant.h"
#include "CPP/Windows/PropVariantConv.h"
#include "CPP/Windows/TimeUtils.h"
#include "CPP/7zip/Common/FileStreams.h"
#include "CPP/7zip/Archive/IArchive.h"
#include "CPP/7zip/IPassword.h"
#include "CPP/7zip/ICoder.h"

#include "include/c7z.h"

#include <algorithm>
#include <new>
#include <string>
#include <vector>
#include <sys/stat.h>

using namespace NWindows;
using std::string;

Z7_DEFINE_GUID(CLSID_CArchiveHandler, k_7zip_GUID_Data1, k_7zip_GUID_Data2, k_7zip_GUID_Data3_Common, 0x10, 0x00, 0x00, 0x01, 0x10, 0x00, 0x00, 0x00);

STDAPI CreateArchiver(const GUID *clsid, const GUID *iid, void **outObject);
STDAPI GetHandlerProperty2(UInt32 formatIndex, PROPID propID, PROPVARIANT *value);
STDAPI GetNumberOfFormats(UINT32 *numFormats);

static UInt64 g_limit = (UInt64)1 << 31;
void c7z_set_memory_limit(uint64_t bytes) { g_limit = bytes; }

static UString wide(const char *s) { UString u; ConvertUTF8ToUnicode(AString(s), u); return u; }
static string narrow(const wchar_t *s) { AString a; ConvertUnicodeToUTF8(UString(s), a); return string(a.Ptr(), a.Len()); }
static string text(const PROPVARIANT &p) { return p.vt == VT_BSTR && p.bstrVal ? narrow(p.bstrVal) : string(); }
static string lower(string s) { for (char &c : s) if (c >= 'A' && c <= 'Z') c += 32; return s; }
static string extension(const string &name) { size_t d = name.rfind('.'); return d == string::npos ? "" : lower(name.substr(d + 1)); }
static string base_name(const string &path) { size_t d = path.rfind('/'); return d == string::npos ? path : path.substr(d + 1); }
static bool flag(const PROPVARIANT &p) { return p.vt == VT_BOOL && p.boolVal != VARIANT_FALSE; }

// MARK: Formats

struct Format { GUID id; string name, exts; std::vector<string> signatures; UInt32 offset = 0, flags = 0; bool canWrite = false; };

static const std::vector<Format> &formats() {
  static const std::vector<Format> all = [] {
    std::vector<Format> v; UInt32 n = 0; GetNumberOfFormats(&n);
    for (UInt32 i = 0; i < n; i++) {
      Format f; NCOM::CPropVariant p;
      auto get = [&](PROPID id) -> const PROPVARIANT & { p.Clear(); GetHandlerProperty2(i, id, &p); return p; };
      auto bytes = [&](PROPID id) { const PROPVARIANT &x = get(id); return x.vt == VT_BSTR ? string((const char *)x.bstrVal, SysStringByteLen(x.bstrVal)) : string(); };
      f.name = text(get(NArchive::NHandlerPropID::kName));
      f.exts = " " + text(get(NArchive::NHandlerPropID::kExtension)) + " ";
      string id = bytes(NArchive::NHandlerPropID::kClassID);
      if (id.size() != sizeof(GUID)) continue;
      memcpy(&f.id, id.data(), sizeof(GUID));
      f.canWrite = flag(get(NArchive::NHandlerPropID::kUpdate));
      get(NArchive::NHandlerPropID::kFlags); if (p.vt == VT_UI4) f.flags = p.ulVal;
      get(NArchive::NHandlerPropID::kSignatureOffset); if (p.vt == VT_UI4) f.offset = p.ulVal;
      string one = bytes(NArchive::NHandlerPropID::kSignature), many = bytes(NArchive::NHandlerPropID::kMultiSignature);
      if (!one.empty()) f.signatures.push_back(one);
      for (size_t k = 0; k < many.size();) { size_t len = (Byte)many[k++]; if (len == 0 || k + len > many.size()) break; f.signatures.push_back(many.substr(k, len)); k += len; }
      v.push_back(f);
    }
    // A disc with both kinds of index: UDF is the fuller one.
    std::stable_sort(v.begin(), v.end(), [](const Format &a, const Format &b) { return (a.name == "Udf") > (b.name == "Udf"); });
    return v;
  }();
  return all;
}
int c7z_format_count(void) { return (int)formats().size(); }
static const Format *format(const char *name) { for (const Format &f : formats()) if (lower(f.name) == lower(name)) return &f; return nullptr; }

// MARK: Callbacks

struct Password {
  bool given = false, asked = false; UString value;
  void set(const char *s) { given = s && *s; value = given ? wide(s) : UString(); }
  HRESULT get(BSTR *out) { asked = true; if (!given) return E_ABORT; return StringToBstr(value, out); }
};

class COpenCallback Z7_final : public IArchiveOpenCallback, public IArchiveOpenVolumeCallback, public ICryptoGetTextPassword, public CMyUnknownImp {
  Z7_IFACES_IMP_UNK_3(IArchiveOpenCallback, IArchiveOpenVolumeCallback, ICryptoGetTextPassword)
public:
  Password password; string dir, name; bool parts = true; unsigned volumes = 0; const c7z_callbacks *cb = nullptr;
};
Z7_COM7F_IMF(COpenCallback::SetTotal(const UInt64 *, const UInt64 *)) { return S_OK; }
Z7_COM7F_IMF(COpenCallback::SetCompleted(const UInt64 *, const UInt64 *)) { return cb && cb->tick && cb->tick(cb->context, 0) ? E_ABORT : S_OK; }
Z7_COM7F_IMF(COpenCallback::GetProperty(PROPID id, PROPVARIANT *value)) {
  NCOM::CPropVariant p;
  if (id == kpidName) p = wide(name.c_str());
  else if (id == kpidIsDir) p = false;
  else if (id == kpidSize) { struct stat s; if (stat((dir + name).c_str(), &s) == 0) p = (UInt64)s.st_size; }
  return p.Detach(value);
}
Z7_COM7F_IMF(COpenCallback::GetStream(const wchar_t *n, IInStream **out)) {
  *out = nullptr;
  string s = narrow(n);
  // Names of further parts come from the archive, so they may not lead out of its folder.
  if (!parts || s.empty() || s.find('/') != string::npos) return S_FALSE;
  CInFileStream *spec = new CInFileStream; CMyComPtr<IInStream> f = spec;
  struct stat st;
  if (stat((dir + s).c_str(), &st) != 0 || !S_ISREG(st.st_mode) || !spec->Open((dir + s).c_str())) return S_FALSE;
  if (s != name) volumes++;
  *out = f.Detach(); return S_OK;
}
Z7_COM7F_IMF(COpenCallback::CryptoGetTextPassword(BSTR *p)) { return password.get(p); }

Z7_CLASS_IMP_NOQIB_1(CSink, ISequentialOutStream)
public:
  const c7z_callbacks *cb = nullptr;
};
Z7_COM7F_IMF(CSink::Write(const void *data, UInt32 size, UInt32 *done)) {
  if (done) *done = 0;
  if (size && cb->write && cb->write(cb->context, data, size)) return E_ABORT;
  if (done) *done = size;
  return S_OK;
}

class CExtractCallback Z7_final : public IArchiveExtractCallback, public ICryptoGetTextPassword, public IArchiveRequestMemoryUseCallback, public CMyUnknownImp {
  Z7_IFACES_IMP_UNK_3(IArchiveExtractCallback, ICryptoGetTextPassword, IArchiveRequestMemoryUseCallback)
  Z7_IFACE_COM7_IMP(IProgress)
public:
  Password password; const c7z_callbacks *cb = nullptr; UInt32 index = 0; bool active = false, noData = false, memory = false, stopped = false;
};
Z7_COM7F_IMF(CExtractCallback::SetTotal(UInt64)) { return S_OK; }
Z7_COM7F_IMF(CExtractCallback::SetCompleted(const UInt64 *v)) { if (cb->tick && cb->tick(cb->context, v ? *v : 0)) { stopped = true; return E_ABORT; } return S_OK; }
Z7_COM7F_IMF(CExtractCallback::GetStream(UInt32 i, ISequentialOutStream **out, Int32 mode)) {
  *out = nullptr; active = noData = false; index = i;
  // An item that was asked for but comes in test mode can't be unpacked. Only its result follows.
  if (mode == NArchive::NExtract::NAskMode::kTest) { active = noData = true; return S_OK; }
  if (mode != NArchive::NExtract::NAskMode::kExtract) return S_OK;
  int r = cb->begin(cb->context, i);
  if (r < 0) { stopped = true; return E_ABORT; }
  if (r > 0) return S_OK;
  CSink *s = new CSink; CMyComPtr<ISequentialOutStream> p = s; s->cb = cb; *out = p.Detach(); active = true;
  return S_OK;
}
Z7_COM7F_IMF(CExtractCallback::PrepareOperation(Int32)) { return S_OK; }
Z7_COM7F_IMF(CExtractCallback::SetOperationResult(Int32 r)) {
  if (!active) return S_OK;
  active = false;
  using namespace NArchive::NExtract::NOperationResult;
  int x = r == kOK ? C7Z_ITEM_OK : r == kUnsupportedMethod ? C7Z_ITEM_METHOD : r == kWrongPassword ? C7Z_ITEM_PASSWORD
        : r == kUnexpectedEnd || r == kUnavailable ? C7Z_ITEM_INCOMPLETE : C7Z_ITEM_DAMAGED;
  if (noData && x == C7Z_ITEM_OK) x = C7Z_ITEM_DAMAGED;
  if (cb->end) cb->end(cb->context, index, x);
  return S_OK;
}
Z7_COM7F_IMF(CExtractCallback::CryptoGetTextPassword(BSTR *p)) { return password.get(p); }
Z7_COM7F_IMF(CExtractCallback::RequestMemoryUse(UInt32 flags, UInt32, UInt32, const wchar_t *, UInt64 required, UInt64 *allowed, UInt32 *answer)) {
  if (flags & NRequestMemoryUseFlags::k_IsReport) return S_OK;
  if (required <= g_limit) { if (allowed && *allowed < required) *allowed = required; *answer = NRequestMemoryAnswerFlags::k_Allow; }
  else { memory = true; *answer = NRequestMemoryAnswerFlags::k_Stop | NRequestMemoryAnswerFlags::k_Limit_Exceeded; }
  return S_OK;
}

// MARK: Opening

struct Layer { CMyComPtr<IInArchive> arc; const Format *format; };
struct c7z_archive {
  // Archives inside others (an image in a disk file, a .001 series) are opened straight through. The last layer is shown.
  std::vector<Layer> layers; unsigned volumes = 0; bool hiddenNames = false, shifted = false;
  string path, link; UString password;
  IInArchive *in() { return layers.back().arc; }
  ~c7z_archive() { while (!layers.empty()) { layers.back().arc->Close(); layers.pop_back(); } }
};

static int result(HRESULT r) {
  if (r == S_OK) return C7Z_OK;
  if (r == E_ABORT) return C7Z_CANCELLED;
  if (r == E_OUTOFMEMORY) return C7Z_MEMORY;
  if (r == E_NOTIMPL) return C7Z_UNSUPPORTED;
  if (r == HRESULT_FROM_WIN32(ENOSPC) || r == (HRESULT)ENOSPC) return C7Z_DISK_FULL;
  return C7Z_FAILED;
}
static void limit_memory(IUnknown *a) {
  CMyComPtr<ISetProperties> set; a->QueryInterface(IID_ISetProperties, (void **)&set);
  if (!set) return;
  // One at a time: a format may know only some of them. Fewer threads need less memory.
  { const wchar_t *n[] = { L"mt" }; NCOM::CPropVariant v[1]; v[0] = (UInt32)2; set->SetProperties(n, v, 1); }
}

/// Tries one format at the start of the stream, or further in when `search` is set.
static int attempt(const Format &f, IInStream *s, bool search, COpenCallback *cb, CMyComPtr<IInArchive> &out) {
  CMyComPtr<IInArchive> a;
  if (CreateArchiver(&f.id, &IID_IInArchive, (void **)&a) != S_OK || !a) return C7Z_NOT_ARCHIVE;
  limit_memory(a);
  if (s->Seek(0, STREAM_SEEK_SET, nullptr) != S_OK) return C7Z_FAILED;
  UInt64 max = search ? (UInt64)1 << 23 : 0;
  cb->password.asked = false;
  HRESULT r;
  try { r = a->Open(s, &max, cb); } catch (const std::bad_alloc &) { r = E_OUTOFMEMORY; } catch (...) { r = S_FALSE; }
  if (cb->password.asked && !cb->password.given) return C7Z_NEEDS_PASSWORD;
  if (r == E_ABORT || r == E_OUTOFMEMORY) return result(r);
  if (r != S_OK) return cb->password.asked ? C7Z_WRONG_PASSWORD : C7Z_NOT_ARCHIVE;
  NCOM::CPropVariant p; UInt32 n = 0, bad = 0;
  a->GetNumberOfItems(&n); a->GetArchiveProperty(kpidErrorFlags, &p); if (p.vt == VT_UI4) bad = p.ulVal;
  if (bad & kpv_ErrorFlags_EncryptedHeadersError) return cb->password.given ? C7Z_WRONG_PASSWORD : C7Z_NEEDS_PASSWORD;
  if (bad & kpv_ErrorFlags_IsNotArc || (n == 0 && bad & (kpv_ErrorFlags_HeadersError | kpv_ErrorFlags_UnexpectedEnd))) { a->Close(); return C7Z_NOT_ARCHIVE; }
  out = a; return C7Z_OK;
}

static int detect(IInStream *s, const string &name, bool inner, COpenCallback *cb, CMyComPtr<IInArchive> &out, const Format *&found, bool &shifted) {
  string head(0x10000, 0), ext = " " + extension(name) + " "; size_t have = 0;
  if (s->Seek(0, STREAM_SEEK_SET, nullptr) != S_OK) return C7Z_FAILED;
  while (have < head.size()) { UInt32 n = 0; if (s->Read(&head[have], (UInt32)(head.size() - have), &n) != S_OK || !n) break; have += n; }
  head.resize(have);
  std::vector<std::pair<const Format *, bool>> order;
  auto add = [&](const Format &f, bool search) { for (auto &o : order) if (o.first == &f && o.second == search) return; order.push_back({ &f, search }); };
  auto signed_ = [&](const Format &f) {
    for (const string &x : f.signatures) if (f.offset + x.size() <= head.size() && head.compare(f.offset, x.size(), x) == 0) return true;
    return false;
  };
  auto named = [&](const Format &f) { return f.exts.find(ext) != string::npos; };
  bool program = head.compare(0, 2, "MZ") == 0 || head.compare(0, 4, "\x7f" "ELF") == 0;
  // Installers and self-extracting archives: what they carry is more useful than the program around it.
  if (program && !inner) for (const char *n : { "Nsis", "7z", "Rar5", "Rar", "zip", "Cab" }) if (const Format *f = format(n)) add(*f, true);
  for (const Format &f : formats()) if (named(f) && signed_(f)) add(f, false);
  for (const Format &f : formats()) if (signed_(f) && !(f.flags & NArcInfoFlags::kByExtOnlyOpen)) add(f, false);
  for (const Format &f : formats()) if (named(f)) add(f, false);
  // Disk images are named freely, and some have their mark at the end or none at all.
  if (inner || ext == " img " || ext == " bin " || ext == " raw " || ext == "  ")
    for (const char *n : { "GPT", "MBR", "FAT", "NTFS", "Ext", "HFS", "APFS", "Iso", "Udf", "tar", "Cpio" }) if (const Format *f = format(n)) add(*f, false);
  int worst = C7Z_NOT_ARCHIVE;
  for (auto &o : order) {
    int r = attempt(*o.first, s, o.second, cb, out);
    if (r == C7Z_OK) { found = o.first; shifted = o.second; return r; }
    if (r != C7Z_NOT_ARCHIVE) { worst = r; if (r == C7Z_CANCELLED || r == C7Z_NEEDS_PASSWORD || r == C7Z_WRONG_PASSWORD) return r; }
  }
  return worst;
}

int c7z_open(const char *file, const char *name, const char *password, const c7z_callbacks *callbacks, c7z_archive **out) {
  *out = nullptr;
  c7z_archive *a = nullptr;
  try {
    string path = file;
    CInFileStream *spec = new CInFileStream; CMyComPtr<IInStream> stream = spec;
    if (!spec->Open(file)) return C7Z_FAILED;
    COpenCallback *cb = new COpenCallback; CMyComPtr<IArchiveOpenCallback> hold = cb;
    cb->password.set(password); cb->cb = callbacks;
    cb->name = base_name(path); cb->dir = path.substr(0, path.size() - cb->name.size());
    a = new c7z_archive; a->password = cb->password.value;
    string shown = name && *name ? name : cb->name;
    int r = C7Z_OK;
    for (int depth = 0; depth < 8; depth++) {
      Layer l { nullptr, nullptr }; bool shifted = false;
      r = detect(stream, shown, depth > 0, cb, l.arc, l.format, shifted);
      if (r != C7Z_OK) {
        if (depth == 0 || r == C7Z_NEEDS_PASSWORD || r == C7Z_WRONG_PASSWORD || r == C7Z_CANCELLED) { delete a; return r; }
        // A joined series that should be an archive but isn't one has a gap.
        if (a->layers.back().format->name == "Split") {
          string e = " " + extension(shown) + " "; bool known = !cb->volumes;
          for (const Format &f : formats()) known = known || (e.size() > 2 && f.exts.find(e) != string::npos);
          if (known) { delete a; return C7Z_PART_MISSING; }
        }
        break;
      }
      a->hiddenNames = cb->password.asked; a->shifted = shifted;
      a->layers.push_back(l);
      cb->parts = false;   // further parts belong to the outermost layer
      const string &n = l.format->name;
      // xz would keep the whole content in memory, programs have nothing to look into.
      if (n == "xz" || n == "PE" || n == "ELF" || n == "MachO" || n == "COFF" || n == "TE") break;
      NCOM::CPropVariant p; l.arc->GetArchiveProperty(kpidMainSubfile, &p);
      if (p.vt != VT_UI4) break;
      UInt32 sub = p.ulVal, count = 0; l.arc->GetNumberOfItems(&count);
      CMyComPtr<IInArchiveGetStream> get; l.arc->QueryInterface(IID_IInArchiveGetStream, (void **)&get);
      CMyComPtr<ISequentialInStream> seq;
      if (sub >= count || !get || get->GetStream(sub, &seq) != S_OK || !seq) break;
      CMyComPtr<IInStream> next; seq.QueryInterface(IID_IInStream, &next);
      if (!next) break;
      NCOM::CPropVariant q; l.arc->GetProperty(sub, kpidPath, &q);
      shown = base_name(text(q)); stream = next;
    }
    a->volumes = cb->volumes;
    *out = a; return C7Z_OK;
  } catch (const std::bad_alloc &) { delete a; return C7Z_MEMORY; } catch (...) { delete a; return C7Z_FAILED; }
}
void c7z_close(c7z_archive *a) { try { delete a; } catch (...) {} }
const char *c7z_format(c7z_archive *a) { return a->layers.back().format->name.c_str(); }
int c7z_can_update(c7z_archive *a) {
  if (a->layers.size() != 1 || a->volumes || a->shifted || !a->layers[0].format->canWrite) return 0;
  NCOM::CPropVariant p; a->in()->GetArchiveProperty(kpidErrorFlags, &p); if (p.vt == VT_UI4 && p.ulVal) return 0;
  p.Clear(); a->in()->GetArchiveProperty(kpidReadOnly, &p); return !flag(p);
}
int c7z_has_encrypted_names(c7z_archive *a) { return a->hiddenNames; }
uint32_t c7z_count(c7z_archive *a) { UInt32 n = 0; a->in()->GetNumberOfItems(&n); return n; }

static bool number(const PROPVARIANT &p, UInt64 &v) { return ConvertPropVariantToUInt64(p, v); }

int c7z_get(c7z_archive *a, uint32_t i, c7z_item *o) {
  try {
    IInArchive *in = a->in(); NCOM::CPropVariant p; UInt64 v = 0;
    auto get = [&](PROPID id) -> const PROPVARIANT & { p.Clear(); in->GetProperty(i, id, &p); return p; };
    a->path = text(get(kpidPath)); a->link = text(get(kpidHardLink));
    o->path = a->path.c_str(); o->hard_link = a->link.c_str();
    o->is_dir = flag(get(kpidIsDir)); o->is_encrypted = flag(get(kpidEncrypted));
    o->is_hidden = flag(get(kpidIsAltStream)) || flag(get(kpidIsDeleted));
    UInt32 attrib = 0, mode = 0; get(kpidAttrib); if (p.vt == VT_UI4) attrib = p.ulVal;
    get(kpidPosixAttrib); if (p.vt == VT_UI4) mode = p.ulVal; else if (attrib & 0x8000) mode = attrib >> 16;
    o->is_symlink = !text(get(kpidSymLink)).empty() || (mode & S_IFMT) == S_IFLNK;
    o->size = !number(get(kpidSize), v) ? -1 : (int64_t)v; if (o->size < 0) o->size = -1;
    o->packed = number(get(kpidPackSize), v) ? (int64_t)v : 0; if (o->packed < 0) o->packed = 0;
    get(kpidMTime); o->modified = 0;
    if (p.vt == VT_FILETIME) { UInt64 t = p.filetime.dwLowDateTime | (UInt64)p.filetime.dwHighDateTime << 32; if (t) o->modified = (double)t / 1e7 - 11644473600.0; }
    return C7Z_OK;
  } catch (...) { return C7Z_FAILED; }
}

/// What the decoder has to keep in memory, from a method such as "LZMA2:26 BCJ" or "LZMA:48m".
static UInt64 dictionary(const string &m) {
  UInt64 most = 0;
  for (size_t at = 0; (at = m.find("LZMA", at)) != string::npos; at += 4) {
    size_t c = m.find(':', at), sp = m.find(' ', at);
    if (c == string::npos || (sp != string::npos && sp < c)) continue;
    char *end = nullptr; UInt64 v = strtoull(m.c_str() + c + 1, &end, 10);
    if (*end == 'k') v <<= 10; else if (*end == 'm') v <<= 20; else if (*end == 'g') v <<= 30; else if (v < 40) v = (UInt64)1 << v;
    most = std::max(most, v);
  }
  return most;
}

int c7z_extract(c7z_archive *a, const uint32_t *indices, uint32_t count, const char *password, const c7z_callbacks *callbacks) {
  try {
    if (!count) return C7Z_OK;
    IInArchive *in = a->in();
    UInt64 need = 0, total = 0, v = 0; bool sized = true; string last;
    for (uint32_t i = 0; i < count; i++) {
      NCOM::CPropVariant p; in->GetProperty(indices[i], kpidMethod, &p);
      string m = text(p); if (m != last) { need = std::max(need, dictionary(m)); last = m; }
    }
    if (need > g_limit) {   // a small archive never fills a large dictionary
      UInt32 n = c7z_count(a);
      for (UInt32 i = 0; i < n; i++) { NCOM::CPropVariant p; in->GetProperty(i, kpidSize, &p); if (number(p, v)) total += v; else sized = false; }
      if (!sized || total > g_limit) return C7Z_MEMORY;
    }
    CExtractCallback *cb = new CExtractCallback; CMyComPtr<IArchiveExtractCallback> hold = cb;
    cb->cb = callbacks; cb->password.set(password); if (!cb->password.given && !a->password.IsEmpty()) { cb->password.given = true; cb->password.value = a->password; }
    HRESULT r = in->Extract(indices, count, 0, cb);
    if (cb->memory) return C7Z_MEMORY;
    if (cb->password.asked && !cb->password.given) return C7Z_NEEDS_PASSWORD;
    return result(r);
  } catch (const std::bad_alloc &) { return C7Z_MEMORY; } catch (...) { return C7Z_FAILED; }
}

// MARK: Writing

static FILETIME file_time(double t) {
  UInt64 v = t <= -11644473600.0 ? 0 : (UInt64)((t + 11644473600.0) * 1e7); FILETIME f; f.dwLowDateTime = (DWORD)v; f.dwHighDateTime = (DWORD)(v >> 32); return f;
}

class CUpdateCallback Z7_final : public IArchiveUpdateCallback, public ICryptoGetTextPassword2, public ICryptoGetTextPassword, public CMyUnknownImp {
  Z7_IFACES_IMP_UNK_3(IArchiveUpdateCallback, ICryptoGetTextPassword2, ICryptoGetTextPassword)
  Z7_IFACE_COM7_IMP(IProgress)
public:
  const c7z_new_item *items = nullptr; IInArchive *base = nullptr; const c7z_callbacks *cb = nullptr; Password password; bool failed = false; UInt64 total = 0;
};
Z7_COM7F_IMF(CUpdateCallback::SetTotal(UInt64 v)) { total = v; return S_OK; }
Z7_COM7F_IMF(CUpdateCallback::SetCompleted(const UInt64 *v)) { return cb && cb->tick && cb->tick(cb->context, v && total ? (UInt64)((double)std::min(*v, total) / (double)total * 1000) : 0) ? E_ABORT : S_OK; }
Z7_COM7F_IMF(CUpdateCallback::GetUpdateItemInfo(UInt32 i, Int32 *data, Int32 *props, UInt32 *index)) {
  const c7z_new_item &x = items[i]; bool old = x.from >= 0;
  if (data) *data = !old;
  if (props) *props = !old || x.path;
  if (index) *index = old ? (UInt32)x.from : (UInt32)(Int32)-1;
  return S_OK;
}
Z7_COM7F_IMF(CUpdateCallback::GetProperty(UInt32 i, PROPID id, PROPVARIANT *value)) {
  try {
    const c7z_new_item &x = items[i]; NCOM::CPropVariant p;
    if (id == kpidPath && x.path) p = wide(x.path);
    else if (x.from >= 0) return base->GetProperty((UInt32)x.from, id, value);
    else switch (id) {
      case kpidIsAnti: case kpidIsAltStream: p = false; break;
      case kpidIsDir: p = x.is_dir != 0; break;
      case kpidSize: p = (UInt64)(x.is_dir ? 0 : x.size); break;
      case kpidPosixAttrib: p = (UInt32)((x.mode & 07777) | (x.is_dir ? S_IFDIR : S_IFREG)); break;
      case kpidAttrib: p = (UInt32)((x.is_dir ? 0x10 : 0x20) | 0x8000 | ((x.mode & 07777) | (x.is_dir ? S_IFDIR : S_IFREG)) << 16); break;
      case kpidMTime: p.SetAsTimeFrom_FT_Prec(file_time(x.modified), k_PropVar_TimePrec_100ns); break;
    }
    return p.Detach(value);
  } catch (...) { return E_OUTOFMEMORY; }
}
Z7_COM7F_IMF(CUpdateCallback::GetStream(UInt32 i, ISequentialInStream **out)) {
  *out = nullptr; const c7z_new_item &x = items[i];
  if (cb && cb->begin && cb->begin(cb->context, i)) return E_ABORT;
  if (x.is_dir) return S_OK;
  CInFileStream *s = new CInFileStream; CMyComPtr<ISequentialInStream> hold = s;
  // Leaving out a file that can't be read would look like success, so everything stops.
  if (!x.file || !s->Open(x.file)) { failed = true; return E_FAIL; }
  *out = hold.Detach(); return S_OK;
}
Z7_COM7F_IMF(CUpdateCallback::SetOperationResult(Int32 r)) { if (r != 0) { failed = true; return E_FAIL; } return S_OK; }
Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword2(Int32 *defined, BSTR *p)) { *defined = password.given; return StringToBstr(password.value, p); }
Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword(BSTR *p)) { return password.get(p); }

int c7z_write(const char *file, const char *name, c7z_archive *base, const c7z_new_item *items, uint32_t count,
              const char *password, int hide_names, int level, uint64_t dict, const c7z_callbacks *callbacks) {
  try {
    CMyComPtr<IOutArchive> out; string kind;
    if (base) {
      if (!c7z_can_update(base)) return C7Z_UNSUPPORTED;
      base->in()->QueryInterface(IID_IOutArchive, (void **)&out); kind = base->layers[0].format->name;
    } else {
      const Format *f = format(name); if (!f || !f->canWrite) return C7Z_UNSUPPORTED;
      CreateArchiver(&f->id, &IID_IOutArchive, (void **)&out); kind = f->name;
    }
    if (!out) return C7Z_UNSUPPORTED;
    bool seven = kind == "7z", packs = seven || kind == "xz" || kind == "bzip2" || kind == "gzip";
    CMyComPtr<ISetProperties> set; out->QueryInterface(IID_ISetProperties, (void **)&set);
    if (set && packs) {
      std::vector<const wchar_t *> n; NCOM::CPropVariant v[4]; unsigned k = 0;
      if (level >= 0) { n.push_back(L"x"); v[k++] = (UInt32)level; }
      n.push_back(L"mt"); v[k++] = (UInt32)2;
      if (dict && level != 0 && (seven || kind == "xz")) { n.push_back(L"d"); wchar_t s[32]; swprintf(s, 32, L"%llub", (unsigned long long)dict); v[k++] = s; }
      if (seven && hide_names && password && *password) { n.push_back(L"he"); v[k++] = true; }
      RINOK(result(set->SetProperties(n.data(), v, k)))
    }
    CUpdateCallback *cb = new CUpdateCallback; CMyComPtr<IArchiveUpdateCallback> hold = cb;
    cb->items = items; cb->base = base ? base->in() : nullptr; cb->cb = callbacks; cb->password.set(password);
    if (!cb->password.given && base && !base->password.IsEmpty()) { cb->password.given = true; cb->password.value = base->password; }
    COutFileStream *spec = new COutFileStream; CMyComPtr<IOutStream> stream = spec;
    if (!spec->Create_ALWAYS(file)) return C7Z_FAILED;
    HRESULT r = out->UpdateItems(stream, count, cb);
    if (cb->failed) return C7Z_FAILED;
    if (cb->password.asked && !cb->password.given) return C7Z_NEEDS_PASSWORD;
    if (r == S_OK) { r = spec->Close(); }
    return result(r);
  } catch (const std::bad_alloc &) { return C7Z_MEMORY; } catch (...) { return C7Z_FAILED; }
}

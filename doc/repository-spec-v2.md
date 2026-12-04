Hosted Pub Repository Specification Version 2
=============================================
This document specifies the REST API that a hosted pub _package repository_ must
implement.

A package repository is a server from which packages can be downloaded,
the default package repository is `'https://pub.dev'`.
It used to be [pub.dartlang.org](https://pub.dartlang.org).

## Hosted URL
A custom package repository is identified by a _hosted-url_, like
`https://pub.dev` or `https://some-server.com/prefix/pub/`.
The _hosted-url_ always includes protocol `http://` or `https://`.
For the purpose of this specification, the _hosted-url_ should always be
normalized such that it doesn't end with a slash (`/`). As all URL end-points
described in this specification includes slash prefix.

For the remainder of this specification, the placeholder `<hosted-url>` will be
used in place of a _hosted-url_ such as:
 * `https://pub.dev`
 * `https://some-server.com/prefix/pub`
 * `https://pub.other-server.com/prefix`
 * `http://localhost:8080`

A _hosted-url_ is **not allowed** to contain:
 * [_user-info_](https://datatracker.ietf.org/doc/html/rfc3986#section-3.2.1),
   example: `https://user:passwd@host.com`.
 * [query-string](https://datatracker.ietf.org/doc/html/rfc3986#section-3.4),
   example: `https://host.com/?key=value`.
 * [fragment](https://datatracker.ietf.org/doc/html/rfc3986#section-3.5),
   example: `https://host.com/#fragment`.


## Custom Package Repository in `pubspec.yaml`
A package can be published to a custom _package repository_ by overwriting the
`publish_to` key in `pubspec.yaml`, illustrated as follows:
```yaml
name: mypkg
version: 1.0.0
publish_to: <hosted-url>
```

When taking dependency upon a package from a custom _package repository_ the
dependency must be specified as follows:
```yaml
name: myapp
dependencies:
  mypkg:
    version: ^1.0.0
    hosted:
      url: <hosted-url>
      name: mypkg
```


## Forward Compatibility
The `dart pub` client will always include an `Accept` header specifying the API
version requested, as follows:

 * `Accept: application/vnd.pub.v2+json`

To ensure forward compatibility all API requests should include an `Accept`
header which specifies the version of the API being used. This allows future
versions of the API to change responses.

Clients are strongly encouraged to specify an `Accept` header. But for
compatibility we will probably want to assume API version `2`,
if no `Accept` header is specified.


## Metadata headers
The `dart pub` client will attach a `User-Agent` header as follows:

 * `User-Agent: Dart pub <sdk-version>`

Custom clients are strongly encouraged to specify a custom `User-Agent` that
allows _package repository operators_ to identify which client a request is
coming from. Including a URL allowing operators to reach owners/authors of the
client is good practice.

 * `User-Agent: my-pub-bot/1.2.3 (+https://github.com/organization/<repository>)`

The `User-Agent` header also allows package repository to determine how many
different clients would be affected by an API change.


## Retrying with Exponential Backoff
The `dart pub` client will retry failed requests with
[exponential backoff](https://en.wikipedia.org/wiki/Exponential_backoff).
This aims to increase robustness against intermittent network issues, while not
overloading servers that are partially failing.

Clients are strongly encouraged to employ exponential backoff starting at 200ms,
400ms, etc. stopping after 5-7 retries. Excessive retries can have a negative impact
on servers and network performance.


## Rejecting Requests
The `dart pub` client will in many cases display error messages when given a
response as follows:

```http
HTTP/1.1 4XX Bad Request
Content-Type: application/vnd.pub.v2+json
{
  "error": {
    "code": "<code>",
    "message": "<message>",
  },
}
```

The `<message>` is intended to be a brief human-readable explanation of what
went wrong and why the request failed. The `<code>` is a text string intended to
allow clients to handle special cases without using regular expressions to
parse the `<message>`.


## Authentication
The `dart pub` client allows users to save an opaque `<token>` for each
`<hosted-url>`. When the `dart pub` client makes a request to a `<hosted-url>`
for which it has a `<token>` stored, it will attach an `Authorization` header
as follows:

 * `Authorization: Bearer <token>`

Tokens can be added to `dart pub` client using the command:

 * `dart pub token add <hosted-url>`

This command will prompt the user for the `<token>` on stdin, reducing the risk
that the `<token>` is accidentally stored in shell history. For security reasons,
authentication can only be used when `<hosted-url>` uses HTTPS. For further
details on token management see: `dart pub token --help`.

The tokens are inserted verbatim in the header, therefore they have to adhere to
 https://www.rfc-editor.org/rfc/rfc6750#section-2.1. This means they must match
 the regex: `^[a-zA-Z0-9._~+/=-]+$`.


### Missing Authentication or Invalid Token
If the server requires authentication and the request does not carry an
`Authorization` header, or the token in the `Authorization` header is invalid
or expired, the server must respond:

```http
HTTP/1.1 401 Unauthorized
WWW-Authenticate: Bearer realm="pub", message="<message>"
```

If the `dart pub` client receives a `401` response and the `dart pub` client has
a token for the given `<hosted-url>`, then the `dart pub` client knows for sure
that the token it has stored for the given `<hosted-url>` is invalid.
Hence, the `dart pub` client shall remove the token from local configuration.
Hence, a server shall not send `401` in cases where a token is valid but does
not have permissions to access the package in question.

When receiving a `401` response the `dart pub` client shall:
 * Abort the current operation (exiting non-zero),
 * Delete any token it may have stored for the given `<hosted-url>`,
 * Inform the user that authentication is required,
 * Print the `<message>` provided by the server.

The `<message>` allows a custom _package server_ to inform the user how a token
may be obtained.
For example, a server might specify a URL from which tokens can be created, as
illustrated below:

```http
GET /packages/mypkg HTTP/1.1
HOST: pub.example.com
User-Agent: Dart pub 2.15.0
Accept: application/vnd.pub.v2+json


HTTP/1.1 401 Unauthorized
WWW-Authenticate: Bearer realm="pub", message="Obtain a token from https://pub.example.com/manage-tokens"
```

The `dart pub` will display the `message` in the terminal, so the user can
discover that they need to navigate to `https://pub.example.com/manage-tokens`. 
Once the user opens this URL in the browser, the server is then free to ask the
user to sign-in using any browser-based authentication mechanism. Once signed in
the server can allow the user to create a token and tell the user to copy/paste
this into stdin for `dart pub token add pub.example.com`.

Package server authors are advised to consider security practices such as:
 * Prevent a token from being returned again after its initial creation.
 * Associate names with tokens (so users can remember what computer they
   create the token for).
 * Record last used date-time for each token.
 * Expire tokens not frequently used.
 * Token rotation through forced expiration.


### Insufficient Permissions

If the server requires authorization and the request carries an `Authorization`
header with a valid token, but this token authenticates the client as a user
that does not have permissions to access the given resource the server must
respond:

```http
HTTP/1.1 403 Forbidden
WWW-Authenticate: Bearer realm="pub", message="<message>"
```

This behaves the same as `401` with the exception that the token will not be
automatically deleted from local configuration by the `dart pub` client. This
makes sense if the token is valid, but doesn't have sufficient permissions.

The `<message>` allows a custom package repository to indicate how sufficient
permissions can be granted. Depending on how permissions are managed on the
server, this could work in many different ways.


## List all versions of a package

**GET** `<hosted-url>/api/packages/<package>`

**Headers:**
* `Accept: application/vnd.pub.v2+json`
* `If-None-Match: <etag>` (optional)

**Response**
* `Content-Type: application/vnd.pub.v2+json`
* `ETag: <etag>` (optional)

```js
{
  "name": "<package>",
  "isDiscontinued": true || false, /* optional field, false if omitted */
  "replacedBy": "<package>", /* optional field, if isDiscontinued == true */
  "advisoriesUpdated": "<date-time>", /* optional field, timestamp of the last time the contents of the advisories API changed for this package */
  "latest": {
    "version": "<version>",
    "retracted": true || false, /* optional field, false if omitted */
    "slsa_level": 2, /* optional field, omitted if the version is not attested */
    "archive_url": "https://.../archive.tar.gz",
    "archive_sha256": "95cbaad58e2cf32d1aa852f20af1fcda1820ead92a4b1447ea7ba1ba18195d27"
    "pubspec": {
      /* pubspec contents as JSON object */
    }
  },
  "versions": [
    {
      "version": "<package>",
      "retracted": true || false, /* optional field, false if omitted */
      "slsa_level": 2, /* optional field, omitted if the version is not attested */
      "archive_url": "https://.../archive.tar.gz",
      "archive_sha256": "95cbaad58e2cf32d1aa852f20af1fcda1820ead92a4b1447ea7ba1ba18195d27"
      "pubspec": {
        /* pubspec contents as JSON object */
      }
    },
    /* additional versions */
  ]
}
```

To fetch the package archive an HTTP `GET` request **following redirects** must
be made to the URL given as `archive_url`.
The response (after following redirects) must be a gzipped TAR archive.

The `archive_url` may be temporary and is allowed to include query-string
parameters. This allows for the server to return signed URLs for S3, GCS, or
other blob storage services. If temporary URLs are returned it is wise to not set
expiration to less than 25 minutes (to allow for retries and clock drift).

The `archive_sha256` should be the hex-encoded sha256 checksum of the file at
archive_url. It is an optional field that allows the pub client to verify the
integrity of the downloaded archive.

The `archive_sha256` also provides an easy way for clients to detect if
something has changed on the server. In the absence of this field, the client can
still download the archive to obtain a checksum and detect changes to the
archive.

If `<hosted-url>` for the server returning `archive_url` is a prefix of
`archive_url`, then the `Authorization: Bearer <token>` is also included when
`archive_url` is requested. Example: if `https://pub.example.com/path` returns
an `archive_url = 'https://pub.example.com/path/...'` then the request for
`https://pub.example.com/path/...` will include `Authorization` header.
This would however, not be the case if the same server returned
`archive_url = 'https://pub.example.com/blob/...'`.

The `advisoriesUpdated` property is optional, if specified the client may assume
that the advisories end-point is supported by the server. If present this must
be a timestamp of when the result from the advisories end-point for this package
changed.

The `slsa_level` property is optional. If present, the version has an
attestation, and the client will fetch and verify it, see
[Fetching Attestations](#fetching-attestations).

### Conditional Requests (ETags)

Package repositories may optionally support standard HTTP conditional requests
using [ETags](https://datatracker.ietf.org/doc/html/rfc9110#section-8.8.3)
(`If-None-Match` / `304 Not Modified`). When an `ETag` response header is
provided, the `dart pub` client may cache it and validate the cached listing on
subsequent requests.

### Fetching Attestations

**GET** `<hosted-url>/api/packages/<package>/versions/<version>/attestation`

**Response**
* `Content-Type: application/json`

The response body is the Sigstore bundle that was supplied when the version was
published, verbatim.

A repository that reports `slsa_level` for a version **must** serve the
attestation for that version: a client that has been told a version is attested
will fail the download if the attestation cannot be retrieved, rather than
install it unverified. Repositories that do not support attestations should
respond `404` here and omit `slsa_level`.

Two consequences of this for repository implementers:

* The attestation must be retrievable *before* a version listing that
  advertises it (with `slsa_level`) is served. A client that gets a `404` here
  does not retry: it fails the download. Repositories that publish the version
  listing through a separate system (e.g. an exported bucket) must order the
  two accordingly.
* A proxy or mirror that passes the version listing through verbatim, but does
  not forward requests to this end-point, breaks every attested package for its
  users. Such a proxy must either forward this end-point or strip `slsa_level`
  from the listings it serves.

The attestation is not a substitute for the repository being trustworthy about
*which* versions are attested; it is what allows the client to check the archive
without trusting the repository about its *contents*.

#### What the client verifies

For an attested version the client checks that:

* the Sigstore bundle verifies against the Sigstore public-good trusted root,
  and was signed by a trusted publishing workflow (currently
  `dart-lang/setup-dart/.github/workflows/publish.yml`);
* the SLSA build provenance it carries names the downloaded archive by its
  sha256; and
* the repository the provenance says the archive was built from is the
  `repository` of the `pubspec.yaml` *inside* the archive.

A passing verification thus proves that the archive was built, unmodified, by
the trusted workflow from the GitHub repository that the archive itself names.
It does **not** prove that this repository is the one authorized to publish the
package: that binding is established by the package repository at publish time,
when it accepts (or rejects) the upload. `pubspec.lock` is unchanged: its
`sha256` binds the archive, including `provenance: true` and `repository:` in
the archive's `pubspec.yaml`.

#### When the client expects an attestation

The client fetches and verifies an attestation, and fails the download if there
is none, when any of the following holds:

* the version listing reports `slsa_level` for the version;
* the archive's `pubspec.yaml` declares `provenance: true`; or
* when upgrading to a newer version of a package whose previously locked version
  declared `provenance: true` in its `pubspec.yaml` (verified against the
  `sha256` recorded in `pubspec.lock`, reading from `PUB_CACHE` or fetching the
  locked archive on a cold cache) or was attested in the local cache. Downgrades
  to older unattested versions remain allowed, and a warning is logged if the
  verified provenance repository changes across versions.

If a package version is already cached without a per-version provenance marker
(for example, populated by an older pub client), an online client still fetches
and verifies the attestation against the cached archive hash and `pubspec.yaml`
without re-downloading the archive.

## Publishing Packages

**GET** `<hosted-url>/api/packages/versions/new`

**Headers:**
* `Accept: application/vnd.pub.v2+json`
* `Authorization: Bearer <token>` (required)

**Response**
* `Content-Type: application/vnd.pub.v2+json`

```js
{
  "url": "<multipart-upload-url>",
  "fields": {
    "<field-1>": "<value-1>",
    "<field-2>": "<value-2>",
    ...,
    "<field-N>": "<value-N>",
  },
  "attestationUrl": "<attestation-upload-url>", // optional
}
```

To publish a package an HTTP `GET` request for
`<hosted-url>/api/packages/versions/new` is made. This request returns an
`<multipart-upload-url>`, a dictionary of fields, and optionally an
`<attestation-upload-url>`, see
[Publishing with an Attestation](#publishing-with-an-attestation). To upload the
package archive a multi-part `POST` request is made to `<multipart-upload-url>`
with fields and the field `file` containing the gzipped tar archive:

```http
POST <path(multipart-upload-url)> HTTP/1.1
Host: <host(multipart-upload-url)>
Content-Length: <length>
Content-Type: multipart/form-data; boundary=<boundary>

--<boundary>
Content-Disposition: form-data; name="<urlencode(field-1)>"
Content-Type: text/plain; charset=utf-8
Content-Transfer-Encoding: binary

<value-1>
--<boundary>
Content-Disposition: form-data; name="<urlencode(field-2)>"
Content-Type: text/plain; charset=utf-8
Content-Transfer-Encoding: binary

<value-2>
...
--<boundary>
Content-Disposition: form-data; name="<urlencode(field-N)>"
Content-Type: text/plain; charset=utf-8
Content-Transfer-Encoding: binary

<value-N>
--<boundary>
Content-Type: application/octet-stream
Content-Disposition: form-data; name="file"; filename="package.tar.gz"

<gzipped archive>
--<boundary>--
```

The above `POST` request to `<multipart-upload-url>` may respond as follows:

```http
HTTP/1.1 204 No Content
Location: <finalize-upload-url>
```

or with an HTTP `303 See Other` redirect to `<finalize-upload-url>`.

### Publishing with an Attestation

A package may be published together with an attestation, such as a
[Sigstore](https://www.sigstore.dev/) bundle attesting to the provenance of the
package archive.

A package repository that supports publishing with attestations must return an
`<attestation-upload-url>` in the `attestationUrl` property of the response from
`<hosted-url>/api/packages/versions/new`. A repository that does not support
publishing with attestations must omit the property. A client that has an
attestation to publish, but did not get an `attestationUrl`, shall abort the
publication with an informative error message, without uploading the package
archive.

The client shall upload the attestation with an HTTP `POST` request to
`<attestation-upload-url>`, before uploading the package archive to
`<multipart-upload-url>`:

```http
POST <path(attestation-upload-url)> HTTP/1.1
Host: <host(attestation-upload-url)>
Content-Type: application/json
Content-Length: <length>

<attestation JSON bundle>
```

As with `archive_url` the client will only attach an `Authorization` if the
`<hosted-url>` is a prefix of `<attestation-upload-url>`. The
`<attestation-upload-url>` may be temporary and is allowed to include
query-string parameters.

If the server accepts the attestation for this upload it should respond:

```http
HTTP/1.1 200 Ok
```

If the server does not accept the attestation it should respond with an error
object, as described below, and the client will abort the publication. The
server is not able to fully validate the attestation at this point, as the
package archive it refers to has not been uploaded yet; the attestation is
validated against the archive when the upload is finalized.

### Finalizing the Upload

The client shall then issue a `GET` request to `<finalize-upload-url>`. As with
`archive_url` the client will only attach an `Authorization` if the
`<hosted-url>` is a prefix of `<finalize-upload-url>`.

The server is allowed to inspect the uploaded archive, together with the
attestation uploaded to `<attestation-upload-url>`, if any. If an attestation
was uploaded, the server must verify it before accepting the publication, and
must reject the publication if:
 * the JSON bundle is malformed or cannot be parsed as a Sigstore bundle,
 * the cryptographic signature cannot be verified against the trusted root, or
 * the artifact digest recorded in the attestation does not match the SHA-256
   hash of the uploaded package archive.

The server may also reject the publication based on the contents of the
attestation, for example if the provenance information (such as the source
repository) does not match the `repository` field in `pubspec.yaml`.

If the server wants to accept the uploaded package the server should respond:

```http
HTTP/1.1 200 Ok
Content-Type: application/vnd.pub.v2+json

{
  "success": {
    "message": "<message>",
  },
}
```

The server is allowed to consider the publishing incomplete until the request
for `<finalize-upload-url>` has been issued. Once this request has succeeded
the package is considered successfully published. If the server has caches that
need to expire before newly published packages become available, or it has
other out-of-band approvals that need to be given it's reasonable to inform the
user about this in the `<message>`.

If the server does not want to accept the uploaded package, it can respond:
```http
HTTP/1.1 400 Bad Request
Content-Type: application/vnd.pub.v2+json
{
  "error": {
    "code": "<code>",
    "message": "<message>",
  },
}
```

This can be used to forbid git dependencies in published packages, limit the
archive size, reject invalid attestations, or enforce any other
repository-specific constraints.

This upload flow allows for archives to be uploaded directly to a signed POST
URL for [S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/HTTPPOSTExamples.html),
[GCS](https://cloud.google.com/storage/docs/xml-api/post-object-forms) or
similar blob storage service. Both the
`<multipart-upload-url>` and `<finalize-upload-url>` are allowed to contain
query-string parameters, and both of these URLs need only be temporary.


## List security advisories for a package

**GET** `<hosted-url>/api/packages/<package>/advisories`

**Headers:**
* `Accept: application/vnd.pub.v2+json`

**Response**
* `Content-Type: application/vnd.pub.v2+json`

```js
{
  "advisories" : [
    {
      /* Security advisory in OSV format, see https://ossf.github.io/osv-schema/ */
    },
    /* additional security advisories */
  ],
  "advisoriesUpdated" : "<date-time>"
}
```

The  `advisories` property is a list of security advisories in [OSV
format](https://ossf.github.io/osv-schema/). The list is empty, if
no security advisory affects this package.

The `affected[].versions` field within a security advisory must be present and
fully populated by a hosted pub-server that provides advisories. Hence, the
`dart pub` client will exclusively rely on `affected[].versions`, and disregard
`affected[].ranges`.

In the `database_specific` field of a security advisory the `dart pub` client
will lookup the property called `pub_display_url`. This property is optional. It
is intended to be used by the client to display a reference url when reporting
security advisories.

The `advisoriesUpdated` property is the most recent timestamp of when the result
from this end-point for this package changed. This can be used for caching
purposes.

------------

## (Deprecated) Inspect a specific version of a package


**Deprecated** as of Dart 2.8, use "List all versions of a package" instead.
Servers should still support this end-point for compatibility with older `pub` clients.

**GET** `<hosted-url>/api/packages/<package>/versions/<version>`

**Headers:**
* `Accept: application/vnd.pub.v2+json`

**Response**
* `Content-Type: application/vnd.pub.v2+json`

```js
{
  "version": "1.1.0",
  "archive_url": "https://.../archive.tar.gz",
  "pubspec": {
    /* pubspec contents as JSON object */
  }
}
```


## (Deprecated) Download a specific version of a package

**Deprecated** as of Dart 2.8, use the `archive_url` returned from the "List all versions of a package".
Servers should still support this end-point for compatibility with older `pub` clients.

**GET** `<hosted-url>/packages/<package>/versions/<version>.tar.gz`

**Headers**
* `Accept: application/octet-stream` (optional)

**Response** (typically through a ´30x` redirect)
* `Content-Type: application/octet-stream`

**Important:** The server MAY redirect the client to a different URL, clients
MUST support redirects.

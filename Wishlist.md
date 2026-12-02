# Beam — Wishlist

Features pospuestas para futuras versiones. Cada entrada incluye contexto suficiente para retomarla sin necesidad de buscar el hilo original.

---

## Cabeceras y status de una respuesta correcta

Hoy solo se ven en errores, interceptors y streams. Retrofit (`Response<T>`), Papyrus (`(T, Response)`) y Get (`Response<T>`) los dan junto al valor. Casos: `Location` tras un 201, `ETag`/`If-None-Match`, totales de paginación, límites de uso.

```swift
@Post("/{userID}/documents")
func create(body: DocDto) async throws(APIError<ErrorDto>) -> (DocDto, HTTPURLResponse)

let (doc, response) = try await endpoint.dataWithResponse()   // Endpoint a mano
```

La macro reconoce la tupla por sintaxis; el mock `on<Route>` devuelve la misma tupla. Sin nombres nuevos.

---

## Formulario y multipart por parámetro

Como `@Field`/`@Part` en Retrofit y `@URLForm`/`@Multipart` en Papyrus, pero con el papel dado por la etiqueta:

```swift
@Post("/oauth/token")
func token(field grant_type: String, field code: String) async throws(APIError<OAuthError>) -> TokenDto
// application/x-www-form-urlencoded

@Post("/{userID}/attachments", task: .upload)
func attach(part file: MultipartForm.Part, part description: String) async throws(APIError<ErrorDto>)
// multipart/form-data, partes en el orden declarado
```

Errores de compilación: `field` con `body`, `field` con `part`, y `field` en GET/HEAD/TRACE (`contentNotAllowed`). Junto con esto, `MultipartForm` admitiría partes con `Data` (hoy solo URL de fichero).

---

## Jitter en los reintentos

`.exponential` da siempre 1, 2, 4… s: si el servidor de sockets se reinicia, todos los clientes reconectan a la vez. Scarlet tiene `ExponentialWithJitter`; [AWS explica el porqué](https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/). Boceto: `.exponential(base: 1, maxDelay: 10, jitter: true)`, empezando por `reconnect: .resilient`.

---

## Retry condicional personalizable

Actualmente la decisión está fija en `APIError.isRetryable(for:)` (método × error, ver README «Retry policies»). Permitir un closure de decisión en `RetryPolicy` para que el consumidor defina qué errores reintentar (como `retryIf` / `modifyRequest` de Ktor):

```swift
RetryPolicy(
    maxAttempts: 3,
    strategy: .exponential(base: 1, maxDelay: 10),
    shouldRetry: { error in error.status != .conflict }
)
```

---

## `Retry-After` en 429 y 503

Hoy un `429 Too Many Requests` no se reintenta nunca, y un `503` se reintenta (solo en métodos idempotentes) con el delay de la `RetryPolicy`, ignorando el header. Leer `Retry-After` ([RFC 9110 §10.2.3](https://www.rfc-editor.org/rfc/rfc9110.html#section-10.2.3): segundos o fecha HTTP) y esperar lo que pide el servidor antes de reintentar.

A decidir:
- Tope de espera: un `Retry-After: 3600` no debe dejar una llamada colgada una hora; por encima del tope, fallar con el error.
- Si consume intentos de la policy o va aparte (como el repeat del 401).
- Si un `429` se reintenta también en POST/PATCH: el servidor no lo procesó, pero RFC 6585 §4 no lo garantiza explícitamente. OkHttp solo repite un `503` con `Retry-After: 0`.
- Cómo lo ven los monitors (`willRetry` con el delay del servidor).

---

## Reintentar un POST idempotente por diseño

Desde Oct 2026 un POST/PATCH que el servidor pudo aplicar (timeout, conexión perdida, 5xx) no se reintenta ([RFC 9110 §9.2.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-9.2.2), [Apple QA1941](https://developer.apple.com/library/archive/qa/qa1941/_index.html)). La RFC sí lo permite cuando el cliente sabe «por diseño o configuración» que esa petición es segura de repetir, p. ej. una ruta que envía un `Idempotency-Key` y el backend deduplica.

Opción: que una ruta lo declare, p. ej. `@Post("/payments", retry: .resilient, idempotent: true)` o una propiedad en `RetryPolicy`, y que `isRetryable(for:)` lo trate como idempotente. Hoy no hay ningún caso en la app que lo necesite: añadirlo cuando aparezca uno.

---

## Métricas estructuradas

Un `MetricsCollector` protocol que reciba eventos tipados (latencia, status code, retries, bytes transferidos) en vez de depender de interceptors genéricos. Integrable con `os_signpost` pero también exportable a backends de analytics:

```swift
@API(host: ..., metrics: AppMetrics.shared)
```

---

## Destino configurable en downloads

Ahora el download siempre copia a `cachesDirectory`. Permitir configurar el directorio destino por endpoint o por llamada, o que el response interceptor pueda decidirlo explícitamente.

---


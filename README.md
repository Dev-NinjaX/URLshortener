# 🚀 High-Performance Distributed URL Shortener

A production-grade, distributed URL Shortener built from scratch using **Java 21**, **Spring Boot 3.3.x**, **Redis 7 (Cache-Aside + Distributed Token Bucket + Mutex Lock)**, and **PostgreSQL 16**.

Engineered for ultra-low latency redirection ($<5\text{ms}$), distributed rate limiting, cache stampede protection, and decoupled asynchronous batch analytics.

---

## 📑 Table of Contents
1. [Architectural Overview](#-architectural-overview)
2. [Core Engineering Concepts](#-core-engineering-concepts)
   - [Base62 Encoding vs Hash Collision Math](#1-base62-encoding-vs-hash-collision-math)
   - [Cache-Aside Pattern & Stampede (Dogpiling) Guard](#2-cache-aside-pattern--stampede-dogpiling-guard)
   - [Distributed Token Bucket Rate Limiting (Redis Lua)](#3-distributed-token-bucket-rate-limiting-redis-lua)
   - [Asynchronous Buffered Batch Analytics](#4-asynchronous-buffered-batch-analytics)
3. [Database & In-Memory Data Models](#-database--in-memory-data-models)
4. [Prerequisites & Getting Started](#-prerequisites--getting-started)
5. [API Specification & Testing Guide](#-api-specification--testing-guide)
6. [Production Tuning & Resiliency](#-production-tuning--resiliency)

---

## 🏛 Architectural Overview

```mermaid
flowchart TD
    Client(["Client / Web Browser"])

    subgraph Ingress ["1. Ingress & Filter Chain"]
        RateFilter["RateLimitingFilter (OncePerRequestFilter)\n• Parses Client IP (CF, X-Forwarded-For)\n• Atomic Lua Execution"]
    end

    subgraph AppServer ["2. Spring Boot 3 Core (Stateless Nodes)"]
        Controller["UrlShortenerController\n• POST /api/v1/shorten\n• GET /{shortCode}"]
        StampedeGuard["CacheStampedeGuard\n• Double-Checked Locking\n• Mutex Lock with Dynamic Jitter\n• Null-Sentinel Penetration Shield"]
        AsyncService["AnalyticsService (@Async)\n• Fire-and-Forget\n• Non-blocking Ring Buffer Push"]
        BatchWorker["AnalyticsBatchProcessor (@Scheduled)\n• Periodic Queue Drainer\n• JdbcTemplate Batch Update"]
    end

    subgraph RedisCluster ["3. Redis 7 In-Memory Cache & Coordination"]
        RateLimitKey[("rate_limit:{ip}\nHash: tokens, last_refill")]
        UrlCacheKey[("url:{shortCode}\nString (TTL: 60m + Jitter)")]
        UrlLockKey[("lock:url:{shortCode}\nDistributed Mutex Lock")]
        AnalyticsQueue[("analytics:clicks:buffer\nRedis FIFO List")]
    end

    subgraph PostgresDB ["4. PostgreSQL 16 Persistence"]
        UrlsTable[("urls Table\nSequence: urls_id_seq\nB-Tree Index on short_code")]
        AnalyticsTable[("click_analytics Table\nComposite Index: (short_code, clicked_at DESC)")]
    end

    %% Ingress Flow
    Client -->|HTTP Request| RateFilter
    RateFilter <-->|Atomic Lua Eval| RateLimitKey
    RateFilter -- "[HTTP 429 Abused]" --> Client
    RateFilter -- "[Allowed]" --> Controller

    %% Shorten & Redirect Flow
    Controller -->|Read shortCode| StampedeGuard
    StampedeGuard <-->|Cache Hit| UrlCacheKey
    StampedeGuard <-->|Mutex Lock| UrlLockKey
    StampedeGuard -.->|Cache Miss| UrlsTable

    %% Redirect + Async Decoupling
    Controller -->|HTTP 302 Found| Client
    Controller -.->|Fire-and-Forget| AsyncService
    AsyncService -->|LPUSH Event JSON| AnalyticsQueue

    %% Batch Write Pipeline
    BatchWorker -->|RPOP Batch Chunks| AnalyticsQueue
    BatchWorker -->|Batch INSERT 99% Fewer Commits| AnalyticsTable
```

---

## 🧠 Core Engineering Concepts

### 1. Base62 Encoding vs Hash Collision Math

#### Why MD5 / SHA-256 Truncation Fails
A common naive approach is hashing long URLs (e.g. `MD5(url)`) and taking the first 7 characters.
By the **Birthday Paradox**, the probability of a hash collision reaches $50\%$ when the number of entries $k$ satisfies:
$$k \approx \sqrt{2 \cdot N \cdot \ln(2)}$$
For 7 characters in Base62 ($N = 62^7 \approx 3.52 \times 10^{12}$):
$$k \approx \sqrt{2 \times 3.52 \times 10^{12} \times 0.693} \approx 2.2 \times 10^6 \text{ entries}$$
After merely **2.2 million URLs**, you will experience constant collision probing loops and database retry overhead.

#### The Sequence-Bijective Mapping Solution
Instead, we derive an exact bijective mapping between a monotonically increasing 64-bit sequence integer (PostgreSQL `BIGSERIAL`) and the Base62 alphabet:
$$\Sigma = \{0\dots9,\, a\dots z,\, A\dots Z\} \quad (|\Sigma| = 62)$$

$$\text{Capacity with 7 characters} = 62^7 = 3,521,614,606,208 \quad (\approx 3.52 \text{ Trillion URLs})$$

Because every integer $N \in \mathbb{N}$ has a strictly unique representation in Base62:
$$\text{Collision Probability} \equiv 0.0\%$$
No hash collision detection loops, database locks, or retries are required.

---

### 2. Cache-Aside Pattern & Stampede (Dogpiling) Guard

When a viral link expires under massive concurrency ($>20,000 \text{ req/s}$), naive cache-aside architectures experience a **Thundering Herd / Cache Stampede**: all 20,000 threads simultaneously observe a cache miss and query PostgreSQL, exhausting HikariCP connection pools and causing database collapse.

#### The Defense Mechanism:
1. **Initial Cache Hit**: Check `url:{shortCode}` in Redis. If found, redirect in $<2\text{ms}$.
2. **Distributed Mutex Lock**: If a cache miss occurs, the thread attempts to acquire `lock:url:{shortCode}` using atomic `SET NX PX 3000`.
3. **Double-Checked Locking**: Inside the lock, the thread re-checks Redis. If another thread just populated it, it exits immediately.
4. **Single-Threaded DB Fetch**: Only **1** thread queries PostgreSQL and stores the result in Redis.
5. **Spin-Wait Read**: Contending threads wait 50ms and read the value newly written to Redis by Thread 1.
6. **Dynamic TTL with Jitter**:
   $$\text{TTL}_{\text{effective}} = \text{TTL}_{\text{base}} + \text{UniformRandom}(0, \text{JitterSeconds})$$
   Prevents mass simultaneous expiration of hot links.
7. **Cache Penetration Sentinel**: Non-existent codes store a sentinel (`@@NULL@@`) for 60 seconds to defeat cache-bypass denial of service attacks.

---

### 3. Distributed Token Bucket Rate Limiting (Redis Lua)

Implemented as an atomic Redis Lua script executing in single-digit microseconds:
- **Zero Client Clock Drift**: Uses `redis.call('TIME')` directly from the Redis server.
- **Continuous Refill**: Tokens regenerate proportionally to elapsed time ($\Delta t \times \text{refill\_rate}$).
- **State in Redis Hash**:
  - `tokens`: Current token count (float/integer)
  - `last_refill`: Unix timestamp in milliseconds
- **RFC Standard Rate-Limit Headers**:
  - `X-RateLimit-Limit`: Maximum burst capacity
  - `X-RateLimit-Remaining`: Tokens left in current window
  - `Retry-After`: Seconds to wait when HTTP 429 is triggered

---

### 4. Asynchronous Buffered Batch Analytics

Redirect latency must never depend on analytical writes.
1. The redirect controller immediately responds with HTTP 302 Found.
2. In the background, Spring's `@Async("analyticsTaskExecutor")` computes a GDPR-compliant SHA-256 hash of the client IP, parses the referrer and user-agent, and pushes JSON to a Redis FIFO List (`LPUSH analytics:clicks:buffer`).
3. An `AnalyticsBatchProcessor` runs every 2 seconds via `@Scheduled`, draining up to 100 events at a time (`RPOP`).
4. Executes a single `JdbcTemplate.batchUpdate()` to PostgreSQL, reducing database write transactions by **99%**.

---

## 🗄 Database & In-Memory Data Models

### PostgreSQL Schema
- **`urls`**:
  - `id`: `BIGSERIAL PRIMARY KEY` (backed by sequence `urls_id_seq`)
  - `short_code`: `VARCHAR(16) NOT NULL UNIQUE` (B-Tree indexed)
  - `long_url`: `TEXT NOT NULL`
  - `created_at`: `TIMESTAMP WITH TIME ZONE NOT NULL`
  - `expires_at`: `TIMESTAMP WITH TIME ZONE`
- **`click_analytics`**:
  - `id`: `BIGSERIAL PRIMARY KEY`
  - `short_code`: `VARCHAR(16) NOT NULL`
  - `clicked_at`: `TIMESTAMP WITH TIME ZONE NOT NULL`
  - `referrer`: `VARCHAR(512)`
  - `user_agent`: `VARCHAR(512)`
  - `ip_hash`: `VARCHAR(64)` (SHA-256 anonymized visitor tracking)
  - Composite Index: `(short_code, clicked_at DESC)` for time-series aggregation.

### Redis Key Patterns
| Key | Type | Purpose | TTL |
| :--- | :--- | :--- | :--- |
| `url:{shortCode}` | String | Cache-aside mapping for long URLs | 60 mins + 0-300s Jitter |
| `lock:url:{shortCode}` | String | Mutex lock token for stampede guard | 3000ms |
| `rate_limit:{ip}` | Hash | Token bucket state (`tokens`, `last_refill`) | Auto-expires on idle |
| `analytics:clicks:buffer`| List | FIFO queue buffering click events | Transient (drained periodically) |

---

## 🛠 Prerequisites & Getting Started

### 1. Prerequisites
- **Java 21+** (`java -version`)
- **Docker & Docker Compose**
- **Maven 3.9+** (or use `./mvnw`)

### 2. Launch Infrastructure Services
Start PostgreSQL 16 and Redis 7 in detached mode:
```powershell
docker compose up -d
```
Verify containers are up and healthy:
```powershell
docker compose ps
```

### 3. Start the Spring Boot Application
```powershell
./mvnw spring-boot:run
```
*(Or run `mvn spring-boot:run` if Maven is installed in PATH).*

The service will start on port `8080`.

---

## 📡 API Specification & Testing Guide

### 1. Shorten a Long URL
Creates a new short code using Base62 encoding derived from PostgreSQL's sequence.

- **Endpoint**: `POST /api/v1/shorten`
- **Headers**: `Content-Type: application/json`

**Request:**
```bash
curl -X POST http://localhost:8080/api/v1/shorten \
  -H "Content-Type: application/json" \
  -d '{
    "longUrl": "https://en.wikipedia.org/wiki/Distributed_computing",
    "ttlSeconds": 86400
  }'
```

**Response (HTTP 201 Created):**
```json
{
  "shortCode": "1",
  "shortUrl": "http://localhost:8080/1",
  "longUrl": "https://en.wikipedia.org/wiki/Distributed_computing",
  "createdAt": "2026-10-29T13:00:00Z",
  "expiresAt": "2026-10-30T13:00:00Z"
}
```

---

### 2. High-Speed 302 Redirection
Resolves the short code through Redis cache-aside and dispatches async analytics.

- **Endpoint**: `GET /{shortCode}`

**Request:**
```bash
curl -i http://localhost:8080/1
```

**Response (HTTP 302 Found):**
```http
HTTP/1.1 302 Found
Location: https://en.wikipedia.org/wiki/Distributed_computing
Cache-Control: no-cache, no-store, max-age=0, must-revalidate
X-RateLimit-Limit: 20
X-RateLimit-Remaining: 19
```

---

### 3. Testing Distributed Rate Limiting (Burst Simulation)
The default bucket holds **20 tokens** and refills at **5 tokens/second**.

Run a burst of 25 rapid requests:
```bash
for i in {1..25}; do curl -s -o /dev/null -w "%{http_code}\n" http://localhost:8080/1; done
```

When tokens are exhausted, the server responds with **HTTP 429**:
```http
HTTP/1.1 429 Too Many Requests
Retry-After: 3
X-RateLimit-Limit: 20
X-RateLimit-Remaining: 0
Content-Type: application/json

{
  "timestamp": "2026-10-29T13:05:00Z",
  "status": 429,
  "error": "Too Many Requests",
  "message": "Rate limit exceeded. Please retry after 3 seconds.",
  "retryAfterSeconds": 3,
  "path": "/1"
}
```

---

### 4. Query Aggregated Analytics
Retrieves click volume, unique visitors (hashed IPs), and top referrers.

- **Endpoint**: `GET /api/v1/analytics/{shortCode}`

**Request:**
```bash
curl http://localhost:8080/api/v1/analytics/1
```

**Response (HTTP 200 OK):**
```json
{
  "shortCode": "1",
  "longUrl": "https://en.wikipedia.org/wiki/Distributed_computing",
  "totalClicks": 21,
  "uniqueVisitors": 1,
  "topReferrers": [
    {
      "referrer": "Direct",
      "count": 21
    }
  ]
}
```

---

## ⚙️ Production Tuning & Resiliency

### HikariCP Connection Pool Sizing
Configured in `application.yml`:
```yaml
spring:
  datasource:
    hikari:
      maximum-pool-size: 20
      minimum-idle: 10
      idle-timeout: 300000
      connection-timeout: 20000
      max-lifetime: 1200000
      leak-detection-threshold: 2000
```
- **Sizing Rule**: Follows the formula $\text{Pool Size} = (2 \times \text{CPU Cores}) + \text{Effective Spindle Count}$. Avoids context-switch thrashing under heavy thread concurrency.

### ThreadPoolTaskExecutor with Backpressure
Configured in `AsyncConfig.java`:
```java
executor.setCorePoolSize(cores * 2);
executor.setMaxPoolSize(cores * 4);
executor.setQueueCapacity(5000);
executor.setRejectedExecutionHandler(new ThreadPoolExecutor.CallerRunsPolicy());
```
- Uses a **bounded queue** (`5000`) with `CallerRunsPolicy`. If incoming requests surge beyond the queue, tasks execute on the calling thread, throttling ingress rather than crashing with an `OutOfMemoryError`.

### Fail-Open Rate Limiting
If Redis temporarily degrades or loses network connectivity, `DistributedRateLimiter` catches the exception and fails **open** (`allowed = true`), ensuring critical URL redirection remains online during cache maintenance windows.

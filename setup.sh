#!/bin/bash

echo "🚀 Setting up Nitter RSS Aggregator on Cloudflare"

# Install wrangler globally if not already installed
if ! command -v wrangler &> /dev/null; then
    echo "Installing Wrangler..."
    npm install -g wrangler
fi

# Login to Cloudflare (user needs to do this manually)
echo "Please run: wrangler login"
echo "Then press Enter to continue..."
read

# Create project directory if it doesn't exist
mkdir -p nitter-worker
cd nitter-worker

# Create src directory
mkdir -p src

# Create the main worker file
cat > src/index.js << 'EOF'
// Cloudflare Worker - Nitter RSS Aggregator
// One file, zero infrastructure, runs on Cloudflare's edge network

export default {
  async scheduled(event, env, ctx) {
    // This runs on a schedule (cron trigger)
    console.log('🔄 Running scheduled RSS fetch');
    await processAllUsers(env);
  },

  async fetch(request, env, ctx) {
    // HTTP endpoint for manual control
    const url = new URL(request.url);
    const path = url.pathname;
    
    // API endpoints
    if (path === '/add' && request.method === 'POST') {
      return await addUser(request, env);
    }
    if (path === '/status') {
      return await getStatus(env);
    }
    if (path === '/run') {
      await processAllUsers(env);
      return new Response(JSON.stringify({ success: true, message: 'Fetch completed' }), {
        headers: { 'Content-Type': 'application/json' }
      });
    }
    
    // Help page
    return new Response(`
      <!DOCTYPE html>
      <html>
      <head><title>Nitter RSS Aggregator</title></head>
      <body>
        <h1>🤖 Nitter RSS Aggregator</h1>
        <p>Running on Cloudflare Workers</p>
        <h2>Endpoints:</h2>
        <ul>
          <li><code>POST /add</code> - Add user (body: {"username":"elonmusk","schedule":"*/15 * * * *"})</li>
          <li><code>GET /status</code> - View all users and stats</li>
          <li><code>GET /run</code> - Manually trigger fetch</li>
        </ul>
        <h2>Example:</h2>
        <pre>
curl -X POST https://your-worker.workers.dev/add \\
  -H "Content-Type: application/json" \\
  -d '{"username":"elonmusk","schedule":"*/15 * * * *"}'
        </pre>
      </body>
      </html>
    `, { headers: { 'Content-Type': 'text/html' } });
  }
};

// ============ DATABASE (Cloudflare D1) ============
// D1 is Cloudflare's SQLite database

async function initDB(env) {
  // Create tables if they don't exist
  await env.DB.exec(`
    CREATE TABLE IF NOT EXISTS users (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      username TEXT UNIQUE NOT NULL,
      schedule TEXT DEFAULT '*/30 * * * *',
      enabled INTEGER DEFAULT 1,
      last_fetched TEXT,
      created_at TEXT DEFAULT CURRENT_TIMESTAMP
    );
    
    CREATE TABLE IF NOT EXISTS posts (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      user_id INTEGER NOT NULL,
      tweet_id TEXT NOT NULL,
      content TEXT,
      published_at TEXT,
      fetched_at TEXT DEFAULT CURRENT_TIMESTAMP,
      UNIQUE(user_id, tweet_id)
    );
    
    CREATE TABLE IF NOT EXISTS fetch_logs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      user_id INTEGER NOT NULL,
      fetched_at TEXT DEFAULT CURRENT_TIMESTAMP,
      status TEXT,
      posts_found INTEGER,
      posts_new INTEGER,
      error_message TEXT
    );
    
    CREATE INDEX IF NOT EXISTS idx_posts_user_id ON posts(user_id);
    CREATE INDEX IF NOT EXISTS idx_users_last_fetched ON users(last_fetched);
  `);
  
  console.log('✅ Database ready');
}

// ============ RSS FETCHER ============
async function fetchUserPosts(username, userId, env) {
  const rssUrl = `https://rss-proxy.chaserice.workers.dev/rss/${username}`;
  
  console.log(`📡 Fetching @${username}...`);
  
  try {
    const response = await fetch(rssUrl, {
      headers: { 'User-Agent': 'Cloudflare-Nitter-Worker/1.0' }
    });
    
    if (!response.ok) {
      throw new Error(`HTTP ${response.status}`);
    }
    
    const text = await response.text();
    
    // Parse RSS XML
    const posts = parseRSS(text, username);
    
    if (posts.length === 0) {
      await logFetch(userId, 'empty', 0, 0, env);
      console.log(`   ℹ️ No posts found`);
      return { newPosts: 0, total: 0 };
    }
    
    let newPostsCount = 0;
    
    // Process each post (limit to 20)
    const recentPosts = posts.slice(0, 20);
    
    for (const post of recentPosts) {
      try {
        // Insert post (ignores duplicates)
        const result = await env.DB.prepare(`
          INSERT OR IGNORE INTO posts (user_id, tweet_id, content, published_at)
          VALUES (?, ?, ?, ?)
        `).bind(userId, post.tweetId, post.content.substring(0, 1000), post.publishedAt).run();
        
        if (result.meta.changes > 0) {
          newPostsCount++;
        }
      } catch (err) {
        console.log(`   ⚠️ Failed to save post: ${err.message}`);
      }
    }
    
    // Update user's last_fetched
    await env.DB.prepare(`
      UPDATE users SET last_fetched = CURRENT_TIMESTAMP WHERE id = ?
    `).bind(userId).run();
    
    // Log success
    await logFetch(userId, 'success', recentPosts.length, newPostsCount, env);
    console.log(`   ✅ ${newPostsCount}/${recentPosts.length} new posts saved`);
    
    return { newPosts: newPostsCount, total: recentPosts.length };
    
  } catch (error) {
    await logFetch(userId, 'error', 0, 0, env, error.message);
    console.log(`   ❌ Failed: ${error.message}`);
    return { newPosts: 0, total: 0, error: error.message };
  }
}

function parseRSS(xmlText, username) {
  const posts = [];
  
  // Simple XML parsing without external libraries
  const itemRegex = /<item>([\s\S]*?)<\/item>/gi;
  let itemMatch;
  
  while ((itemMatch = itemRegex.exec(xmlText)) !== null && posts.length < 20) {
    const item = itemMatch[1];
    
    // Extract title
    const titleMatch = item.match(/<title><!\[CDATA\[(.*?)\]\]><\/title>/);
    let content = titleMatch ? titleMatch[1] : '';
    content = content.replace(`${username}: `, '').trim();
    
    // Extract link (tweet URL)
    const linkMatch = item.match(/<link>(.*?)<\/link>/);
    const link = linkMatch ? linkMatch[1] : '';
    const tweetId = link.split('/').pop();
    
    // Extract pub date
    const pubDateMatch = item.match(/<pubDate>(.*?)<\/pubDate>/);
    const publishedAt = pubDateMatch ? new Date(pubDateMatch[1]).toISOString() : new Date().toISOString();
    
    if (tweetId && content) {
      posts.push({
        tweetId,
        content,
        publishedAt,
        link
      });
    }
  }
  
  return posts;
}

async function logFetch(userId, status, postsFound, postsNew, env, errorMsg = null) {
  await env.DB.prepare(`
    INSERT INTO fetch_logs (user_id, status, posts_found, posts_new, error_message)
    VALUES (?, ?, ?, ?, ?)
  `).bind(userId, status, postsFound, postsNew, errorMsg).run();
}

// ============ SCHEDULER ============
async function processAllUsers(env) {
  console.log(`\n🔍 Checking due users... ${new Date().toISOString()}`);
  
  await initDB(env);
  
  // Get all enabled users
  const users = await env.DB.prepare(`
    SELECT id, username, schedule, last_fetched 
    FROM users 
    WHERE enabled = 1
  `).all();
  
  if (!users.results || users.results.length === 0) {
    console.log('   No users configured');
    return;
  }
  
  let ranCount = 0;
  
  for (const user of users.results) {
    if (shouldRunNow(user.schedule, user.last_fetched)) {
      console.log(`\n⏰ Running scheduled fetch for @${user.username}`);
      await fetchUserPosts(user.username, user.id, env);
      ranCount++;
    }
  }
  
  if (ranCount === 0) {
    console.log('   No users due for fetch');
  }
  
  console.log(`\n✅ Completed: ${ranCount} users processed`);
}

function shouldRunNow(cronExpression, lastFetched) {
  if (!lastFetched) return true;
  
  const lastRun = new Date(lastFetched);
  const now = new Date();
  const minutesSinceLastRun = (now - lastRun) / (1000 * 60);
  
  // Handle common patterns
  if (cronExpression === '*/5 * * * *') return minutesSinceLastRun >= 5;
  if (cronExpression === '*/15 * * * *') return minutesSinceLastRun >= 15;
  if (cronExpression === '*/30 * * * *') return minutesSinceLastRun >= 30;
  if (cronExpression === '0 * * * *') return minutesSinceLastRun >= 60;
  if (cronExpression === '0 */2 * * *') return minutesSinceLastRun >= 120;
  if (cronExpression === '0 0 * * *') return minutesSinceLastRun >= 1440;
  
  return minutesSinceLastRun >= 30;
}

// ============ API HANDLERS ============
async function addUser(request, env) {
  await initDB(env);
  
  try {
    const body = await request.json();
    const { username, schedule } = body;
    
    // Validate username
    if (!username || !/^[a-zA-Z0-9_]{1,15}$/.test(username)) {
      return new Response(JSON.stringify({ error: 'Invalid username' }), {
        status: 400,
        headers: { 'Content-Type': 'application/json' }
      });
    }
    
    const finalSchedule = schedule || '*/30 * * * *';
    
    try {
      await env.DB.prepare(`
        INSERT INTO users (username, schedule) 
        VALUES (?, ?)
      `).bind(username, finalSchedule).run();
      
      return new Response(JSON.stringify({ 
        success: true, 
        message: `Added @${username} with schedule: ${finalSchedule}` 
      }), {
        headers: { 'Content-Type': 'application/json' }
      });
    } catch (err) {
      if (err.message.includes('UNIQUE')) {
        return new Response(JSON.stringify({ error: 'User already exists' }), {
          status: 409,
          headers: { 'Content-Type': 'application/json' }
        });
      }
      throw err;
    }
  } catch (error) {
    return new Response(JSON.stringify({ error: error.message }), {
      status: 500,
      headers: { 'Content-Type': 'application/json' }
    });
  }
}

async function getStatus(env) {
  await initDB(env);
  
  // Get users with post counts
  const users = await env.DB.prepare(`
    SELECT 
      u.id,
      u.username,
      u.schedule,
      u.enabled,
      u.last_fetched,
      COUNT(p.id) as total_posts,
      (SELECT COUNT(*) FROM fetch_logs WHERE user_id = u.id AND status = 'success') as success_fetches,
      (SELECT COUNT(*) FROM fetch_logs WHERE user_id = u.id AND status = 'error') as failed_fetches
    FROM users u
    LEFT JOIN posts p ON u.id = p.user_id
    GROUP BY u.id
    ORDER BY u.last_fetched DESC NULLS LAST
  `).all();
  
  // Get stats
  const stats = await env.DB.prepare(`
    SELECT 
      (SELECT COUNT(*) FROM users WHERE enabled = 1) as active_users,
      (SELECT COUNT(*) FROM users) as total_users,
      (SELECT COUNT(*) FROM posts) as total_posts,
      (SELECT COUNT(*) FROM fetch_logs WHERE status = 'success') as successful_fetches,
      (SELECT COUNT(*) FROM fetch_logs WHERE status = 'error') as failed_fetches
  `).get();
  
  return new Response(JSON.stringify({
    users: users.results,
    stats: stats.results
  }, null, 2), {
    headers: { 'Content-Type': 'application/json' }
  });
}
EOF

# Create wrangler.toml (will be updated with database ID later)
cat > wrangler.toml << 'EOF'
name = "nitter-aggregator"
main = "src/index.js"
compatibility_date = "2024-01-01"

[triggers]
crons = ["*/5 * * * *"]

[[d1_databases]]
binding = "DB"
database_name = "nitter-db"
database_id = "YOUR_DATABASE_ID"
EOF

echo "✅ Project files created!"
echo ""
echo "Next steps:"
echo "1. Create the D1 database: npx wrangler d1 create nitter-db"
echo "2. Copy the database_id from the output and replace YOUR_DATABASE_ID in wrangler.toml"
echo "3. Deploy: npx wrangler deploy"
echo ""
echo "Your worker will be available at: https://nitter-aggregator.your-subdomain.workers.dev"
import json
import os
import urllib.request
import urllib.parse
import time

# তোমার HSK 1-4 কোর্স JSON ফাইলগুলোর পাথ
course_files = [
    "assets/vocab/hanzi_course_300.json",
    "assets/vocab/hanzi_course_hsk3.json",
    "assets/vocab/hanzi_course_hsk4.json"
]

output_file = "assets/vocab/hanzi_strokes.json"
unique_chars = set()

# ১. সবগুলো কোর্স ফাইল থেকে ইউনিক চাইনিজ অক্ষর বের করা
def extract_chars(obj):
    if isinstance(obj, dict):
        for v in obj.values():
            extract_chars(v)
    elif isinstance(obj, list):
        for item in obj:
            extract_chars(item)
    elif isinstance(obj, str):
        for ch in obj:
            # শুধু চাইনিজ (CJK) অক্ষর ফিল্টার করা
            if '\u4e00' <= ch <= '\u9fff':
                unique_chars.add(ch)

for path in course_files:
    if os.path.exists(path):
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
            extract_chars(data)
        print(f"Loaded: {path}")
    else:
        print(f"Skipped (not found): {path}")

sorted_chars = sorted(list(unique_chars))
print(f"\nমোট ইউনিক চাইনিজ অক্ষর পাওয়া গেছে: {len(sorted_chars)} টি।")

# ২. jsdelivr CDN থেকে প্রতিটি অক্ষরের স্ট্রোক ডেটা ডাউনলোড করা
strokes_data = {}
if os.path.exists(output_file):
    try:
        with open(output_file, "r", encoding="utf-8") as f:
            strokes_data = json.load(f)
        print(f"আগের সেভ করা অক্ষর পাওয়া গেছে: {len(strokes_data)} টি।")
    except Exception:
        pass

base_url = "https://cdn.jsdelivr.net/npm/hanzi-writer-data@latest/"

for idx, char in enumerate(sorted_chars, 1):
    if char in strokes_data:
        continue  # আগে ডাউনলোড করা থাকলে স্কিপ করবে

    encoded_char = urllib.parse.quote(char)
    url = f"{base_url}{encoded_char}.json"
    try:
        req = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
        with urllib.request.urlopen(req, timeout=10) as response:
            char_json = json.loads(response.read().decode("utf-8"))
            strokes_data[char] = char_json
            print(f"[{idx}/{len(sorted_chars)}] ✅ ডাউনলোড হয়েছে: {char}")
    except Exception as e:
        print(f"[{idx}/{len(sorted_chars)}] ❌ এরর ({char}): {e}")
    
    # সার্ভারে চাপ না দিতে সামান্য বিরতি
    time.sleep(0.05)

# ৩. ফাইনাল JSON ফাইল সেভ করা
os.makedirs(os.path.dirname(output_file), exist_ok=True)
with open(output_file, "w", encoding="utf-8") as f:
    json.dump(strokes_data, f, ensure_ascii=False, separators=(',', ':'))

print(f"\n🎉 কাজ শেষ! মোট {len(strokes_data)} টি অক্ষরের স্ট্রোক ডেটা সেভ হয়েছে: {output_file}")

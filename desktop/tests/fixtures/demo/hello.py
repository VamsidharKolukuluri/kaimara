def greet(name):
    words = ["Hello", name]
    return ", ".join(words) + "!"


total = 0
for n in [1, 2, 3]:
    total += n
print(greet("Kaimara"))
print("total", total)
print("naïve café ✓")

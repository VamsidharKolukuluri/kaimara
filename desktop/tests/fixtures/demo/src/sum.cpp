#include <iostream>
#include <vector>

int main() {
    std::vector<int> v{1, 2, 3};
    int total = 0;
    for (int x : v) total += x;
    std::cout << "sum " << total << "\n";
    return 0;
}

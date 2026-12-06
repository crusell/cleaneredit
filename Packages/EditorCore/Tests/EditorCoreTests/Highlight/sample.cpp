// Comment
#include <vector>
#include <string>

namespace editor {

template <typename T>
class Buffer : public Base {
public:
    explicit Buffer(size_t n) : data_(n) {}
    virtual ~Buffer() = default;
    T& at(size_t i) { return data_[i]; }
private:
    std::vector<T> data_;
};

}  // namespace editor

int main() {
    auto b = editor::Buffer<int>(10);
    std::string s = "text";
    return b.at(0) + nullptr == nullptr;
}

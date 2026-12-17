struct S {
    a: i32,
}

impl Drop for S {
    fn drop(&mut self) {
        self = S { a: 2 };
    }
}

fn main() {}

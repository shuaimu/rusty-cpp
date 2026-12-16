struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// `_x` is an ordinary variable: it lives until the end of its scope.
fn main() {
    let _x = D { id: 1 };
    println!("{}", 0);
}

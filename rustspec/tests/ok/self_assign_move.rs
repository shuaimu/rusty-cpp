struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// `x = x;` moves x out and back in: nothing is dropped.
fn main() {
    let mut x = D { id: 1 };
    x = x;
    println!("{}", 0);
}

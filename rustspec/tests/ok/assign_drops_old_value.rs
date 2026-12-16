struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// Assigning to a live variable drops what it held.
fn main() {
    let mut x = D { id: 1 };
    x = D { id: 2 };
    x = D { id: 3 };
    println!("{}", 0);
}
